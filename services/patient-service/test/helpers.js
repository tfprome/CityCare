// Test helpers: run an Express app on a random local port and call it with fetch.
const express = require('express');

// Kept at load time, so a test that mocks globalThis.fetch does not change how the helper calls the app.
const realFetch = globalThis.fetch;

async function serve(setup) {
  const app = express();
  app.use(express.json());
  setup(app);
  const server = await new Promise((resolve) => {
    const s = app.listen(0, '127.0.0.1', () => resolve(s));
  });
  const base = `http://127.0.0.1:${server.address().port}`;
  return {
    base,
    get: (path, headers = {}) => realFetch(base + path, { headers }),
    close: () => new Promise((resolve) => server.close(resolve)),
  };
}

module.exports = { serve };
