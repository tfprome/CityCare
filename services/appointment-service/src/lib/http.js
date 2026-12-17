const { log, currentRequestId } = require('./logger');

// Direct service-to-service HTTP calls, authenticated with the shared internal key. The current
// request id is passed on, so the called service logs under the same id.
async function callService(url, { method = 'GET', body, timeoutMs = 5000 } = {}) {
  const res = await fetch(url, {
    method,
    headers: {
      'content-type': 'application/json',
      'x-internal-key': process.env.INTERNAL_API_KEY,
      ...(currentRequestId() && { 'x-request-id': currentRequestId() }),
    },
    body: body ? JSON.stringify(body) : undefined,
    signal: AbortSignal.timeout(timeoutMs),
  });
  const text = await res.text();
  const data = text ? JSON.parse(text) : null;
  if (!res.ok) {
    const err = new Error(`${method} ${url} -> ${res.status}: ${data?.error || text}`);
    err.status = res.status;
    throw err;
  }
  return data;
}

// Wraps async route handlers so thrown errors reach the error middleware.
const asyncHandler = (fn) => (req, res, next) => Promise.resolve(fn(req, res, next)).catch(next);

function errorHandler(err, req, res, _next) {
  const status = err.status && err.status < 600 ? err.status : 500;
  if (status >= 500) log.error(err, { method: req.method, route: req.routeTemplate });
  res.status(status).json({ error: err.expose || status < 500 ? err.message : 'Internal server error' });
}

function httpError(status, message) {
  const err = new Error(message);
  err.status = status;
  err.expose = true;
  return err;
}

module.exports = { callService, asyncHandler, errorHandler, httpError };
