// Structured logs: one JSON object per line on stdout (warn and error on stderr), so Loki can filter
// by any field. Every line written while a request or a RabbitMQ message is being handled carries its
// request_id, so one id follows a request through nginx, the gateway, each service and the events it
// causes.
//
//   {"time":"...","level":"info","service":"appointment-service","request_id":"...","msg":"..."}
//
//   log.info(msg, fields?)    fields: extra keys for the line; an Error goes under "err" with its stack
//   log.error(err)            an Error alone: its message becomes msg
//   LOG_LEVEL=debug|info|warn|error (default info). Probe and /metrics requests are logged at debug.
const { AsyncLocalStorage } = require('node:async_hooks');
const { randomUUID } = require('node:crypto');

// "hcm-appointment-service" -> "appointment-service" (package.json is copied into the image).
const SERVICE = require('../../package.json').name.replace(/^hcm-/, '');

const LEVELS = { debug: 10, info: 20, warn: 30, error: 40 };
const MIN_LEVEL = LEVELS[process.env.LOG_LEVEL] ?? LEVELS.info;

const context = new AsyncLocalStorage();
const currentRequestId = () => context.getStore()?.requestId;

// An incoming id is kept only if it looks like an id: a client can't inject log lines or huge values.
const VALID_ID = /^[\w.:-]{1,128}$/;
const acceptId = (id) => (typeof id === 'string' && VALID_ID.test(id) ? id : randomUUID());

// Runs fn with a request id (a valid given one, else a new one). Used for RabbitMQ messages.
const runWithRequestId = (id, fn) => context.run({ requestId: acceptId(id) }, fn);

const serializeError = (err) => ({ name: err.name, message: err.message, stack: err.stack });

// Builds one log line (without the newline). Separate from write() so tests can check it.
function formatEntry(level, msg, fields) {
  if (msg instanceof Error) {
    fields = { err: msg, ...fields };
    msg = msg.message;
  }
  if (fields instanceof Error) fields = { err: fields };
  const entry = { time: new Date().toISOString(), level, service: SERVICE };
  const requestId = currentRequestId();
  if (requestId) entry.request_id = requestId;
  entry.msg = String(msg);
  for (const [key, value] of Object.entries(fields || {})) {
    if (!(key in entry)) entry[key] = value instanceof Error ? serializeError(value) : value;
  }
  return JSON.stringify(entry);
}

function write(level, msg, fields) {
  if (LEVELS[level] < MIN_LEVEL) return;
  const stream = LEVELS[level] >= LEVELS.warn ? process.stderr : process.stdout;
  stream.write(`${formatEntry(level, msg, fields)}\n`);
}

// Methods on an object, so tests can silence one with mock.method(log, 'error', ...).
const log = {
  debug: (msg, fields) => write('debug', msg, fields),
  info: (msg, fields) => write('info', msg, fields),
  warn: (msg, fields) => write('warn', msg, fields),
  error: (msg, fields) => write('error', msg, fields),
};

// The route template ("/appointments/:id"), not the URL, so ids never become separate series or
// log values to group by. Express sets req.route when a route matches, and req.baseUrl is right only
// at that moment (an error passed to next() resets it), so the full template is captured then.
function trackRoute(req) {
  let route;
  Object.defineProperty(req, 'route', {
    configurable: true,
    enumerable: true,
    get: () => route,
    set: (value) => {
      route = value;
      if (value?.path) req.routeTemplate = (req.baseUrl || '') + value.path;
    },
  });
}
const routeOf = (req) => req.routeTemplate || 'unmatched';

const QUIET_PATHS = new Set(['/live', '/health', '/metrics']);

// First middleware of the app: takes the caller's x-request-id (or makes one), returns it in the
// response, keeps it in req.headers so a proxy forwards it, and writes one access line per request.
function requestContext(req, res, next) {
  const requestId = acceptId(req.get('x-request-id'));
  req.id = requestId;
  req.headers['x-request-id'] = requestId;
  res.setHeader('x-request-id', requestId);
  trackRoute(req);

  const start = process.hrtime.bigint();
  res.on('finish', () => {
    const fields = {
      method: req.method,
      path: req.originalUrl.split('?')[0],
      route: routeOf(req),
      status: res.statusCode,
      duration_ms: Math.round(Number(process.hrtime.bigint() - start) / 1e5) / 10,
    };
    const level = QUIET_PATHS.has(req.path) ? 'debug' : res.statusCode >= 500 ? 'error' : 'info';
    context.run({ requestId }, () => log[level](`${req.method} ${fields.path} ${res.statusCode}`, fields));
  });
  context.run({ requestId }, next);
}

module.exports = { log, formatEntry, SERVICE, requestContext, currentRequestId, runWithRequestId, routeOf, QUIET_PATHS };
