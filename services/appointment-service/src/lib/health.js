// Health endpoints used by Kubernetes probes and monitoring.
//   GET /live   liveness: the process answers. No dependency checks, so a database outage
//               does not make Kubernetes restart every pod.
//   GET /health readiness: runs every dependency check (2 s timeout each).
//               200 {status:"ok"} when all are up, 503 {status:"degraded"} otherwise.
//               503 {status:"shutting-down"} once SIGTERM is received, so Kubernetes stops
//               sending traffic before the pod closes.
const express = require('express');
const { isShuttingDown } = require('./shutdown');
const { log } = require('./logger');

const TIMEOUT_MS = 2000;

function withTimeout(promise, ms) {
  let timer;
  const timeout = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error(`timed out after ${ms}ms`)), ms);
  });
  return Promise.race([promise, timeout]).finally(() => clearTimeout(timer));
}

// checks: { name: async () => { throw if unhealthy } }
function healthRoutes(service, checks) {
  const router = express.Router();

  router.get('/live', (req, res) => res.json({ service, status: 'ok' }));

  router.get('/health', async (req, res) => {
    if (isShuttingDown()) return res.status(503).json({ service, status: 'shutting-down' });
    const results = await Promise.all(
      Object.entries(checks).map(async ([name, check]) => {
        try {
          await withTimeout(Promise.resolve().then(check), TIMEOUT_MS);
          return [name, 'up'];
        } catch (err) {
          log.error(`[health] ${name} check failed: ${err.message}`, { check: name });
          return [name, 'down'];
        }
      })
    );
    const result = Object.fromEntries(results);
    const healthy = Object.values(result).every((s) => s === 'up');
    res.status(healthy ? 200 : 503).json({ service, status: healthy ? 'ok' : 'degraded', checks: result });
  });

  return router;
}

module.exports = { healthRoutes };
