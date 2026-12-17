// Graceful shutdown on SIGTERM (docker stop, kubectl rollout) and SIGINT (Ctrl+C).
// tini (PID 1 in the image) forwards the signal to node. Steps run once, in order:
// stop taking requests and finish the ones in flight, then close the broker and database.
// If anything hangs, a timer forces the exit before Docker (10 s) or Kubernetes (30 s) kills us.
const { log } = require('./logger');

const TIMEOUT_MS = Number(process.env.SHUTDOWN_TIMEOUT_MS || 8000);

let shuttingDown = false;
const isShuttingDown = () => shuttingDown;

// steps: [[label, async () => {...}], ...]
function onShutdown(name, steps) {
  const handler = async (signal) => {
    if (shuttingDown) return; // a second signal does not start a second shutdown
    shuttingDown = true;
    log.info(`[${name}] ${signal} received, shutting down`);

    setTimeout(() => {
      log.error(`[${name}] shutdown timed out after ${TIMEOUT_MS} ms, forcing exit`);
      process.exit(1);
    }, TIMEOUT_MS).unref();

    let code = 0;
    for (const [label, step] of steps) {
      try {
        await step();
        log.info(`[${name}] ${label} closed`);
      } catch (err) {
        code = 1;
        log.error(`[${name}] closing ${label} failed: ${err.message}`);
      }
    }
    log.info(`[${name}] shutdown complete, exit ${code}`);
    process.exit(code);
  };
  process.on('SIGTERM', handler);
  process.on('SIGINT', handler);
}

// Stops accepting connections and resolves when in-flight requests have finished
// (Node 22 also closes idle keep-alive connections here).
const closeServer = (server) =>
  new Promise((resolve, reject) => server.close((err) => (err ? reject(err) : resolve())));

module.exports = { onShutdown, isShuttingDown, closeServer };
