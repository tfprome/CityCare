// lib/logger.js and lib/metrics.js: request ids, JSON log lines and the Prometheus metrics.
// Each test file runs in its own process, so LOG_LEVEL set here keeps the access lines out of the output.
process.env.LOG_LEVEL = 'error';
process.env.INTERNAL_API_KEY = 'test-internal-key';

const { test, describe, before, after } = require('node:test');
const assert = require('node:assert/strict');
const express = require('express');
const { formatEntry, requestContext, currentRequestId, runWithRequestId, SERVICE } = require('../src/lib/logger');
const { httpMetrics, metricsHandler, register } = require('../src/lib/metrics');
const { callService } = require('../src/lib/http');

const realFetch = globalThis.fetch;

// The middleware order used by every service's src/index.js.
async function startApp() {
  const app = express();
  app.use(requestContext);
  app.use(httpMetrics());
  app.use(express.json());
  app.get('/metrics', metricsHandler);
  app.get('/health', (req, res) => res.json({ status: 'ok' }));

  const router = express.Router();
  router.get('/:id', (req, res) => res.json({ id: req.params.id, requestId: currentRequestId() }));
  router.post('/:id/echo', (req, res) => res.json({ body: req.body, requestId: currentRequestId() }));
  router.get('/:id/fail', (req, res, next) => next(Object.assign(new Error('boom'), { status: 503 })));
  app.use('/things', router);
  app.use((err, req, res, _next) => res.status(err.status || 500).json({ error: err.message }));

  const server = await new Promise((resolve) => { const s = app.listen(0, '127.0.0.1', () => resolve(s)); });
  const base = `http://127.0.0.1:${server.address().port}`;
  return { base, close: () => new Promise((r) => server.close(r)) };
}

// Reads one sample of a counter from the registry; 0 when the series does not exist yet.
async function count(name, labels) {
  const metric = (await register.getMetricsAsJSON()).find((m) => m.name === name);
  const sample = metric?.values.find((v) => Object.entries(labels).every(([k, val]) => v.labels[k] === val));
  return sample ? sample.value : 0;
}

describe('lib/logger: request ids', () => {
  let app;
  before(async () => { app = await startApp(); });
  after(() => app.close());

  test('no x-request-id -> a new UUID, returned in the response and seen by the handler', async () => {
    const res = await realFetch(`${app.base}/things/1`);
    const id = res.headers.get('x-request-id');
    assert.match(id, /^[0-9a-f-]{36}$/);
    assert.equal((await res.json()).requestId, id);
  });

  test('a valid x-request-id is kept', async () => {
    const res = await realFetch(`${app.base}/things/1`, { headers: { 'x-request-id': 'nginx-abc123' } });
    assert.equal(res.headers.get('x-request-id'), 'nginx-abc123');
    assert.equal((await res.json()).requestId, 'nginx-abc123');
  });

  test('an invalid x-request-id (spaces, too long) is replaced', async () => {
    for (const bad of ['two words', 'x'.repeat(200)]) {
      const res = await realFetch(`${app.base}/things/1`, { headers: { 'x-request-id': bad } });
      assert.notEqual(res.headers.get('x-request-id'), bad);
    }
  });

  test('the id survives the JSON body parser', async () => {
    const res = await realFetch(`${app.base}/things/1/echo`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', 'x-request-id': 'body-1' },
      body: JSON.stringify({ a: 1 }),
    });
    assert.deepEqual(await res.json(), { body: { a: 1 }, requestId: 'body-1' });
  });

  test('callService passes the current request id on', async (t) => {
    const fetchMock = t.mock.method(globalThis, 'fetch', async () => new Response('{}', { status: 200 }));
    await runWithRequestId('call-7', () => callService('http://svc/x'));
    assert.equal(fetchMock.mock.calls[0].arguments[1].headers['x-request-id'], 'call-7');
  });

  test('outside a request, callService sends no request id', async (t) => {
    const fetchMock = t.mock.method(globalThis, 'fetch', async () => new Response('{}', { status: 200 }));
    await callService('http://svc/x');
    assert.equal(fetchMock.mock.calls[0].arguments[1].headers['x-request-id'], undefined);
  });
});

describe('lib/logger: JSON lines', () => {
  test('one JSON object with time, level, service, request_id, msg and the extra fields', () => {
    const line = runWithRequestId('log-1', () => formatEntry('info', 'hello', { route: '/x' }));
    const entry = JSON.parse(line);
    assert.equal(entry.level, 'info');
    assert.equal(entry.service, SERVICE);
    assert.equal(entry.request_id, 'log-1');
    assert.equal(entry.msg, 'hello');
    assert.equal(entry.route, '/x');
    assert.ok(!Number.isNaN(Date.parse(entry.time)));
  });

  test('an Error becomes msg plus err with its stack', () => {
    const entry = JSON.parse(formatEntry('error', new Error('broken')));
    assert.equal(entry.msg, 'broken');
    assert.equal(entry.err.message, 'broken');
    assert.match(entry.err.stack, /Error: broken/);
    assert.equal(entry.request_id, undefined);
  });

  test('extra fields cannot overwrite the standard ones', () => {
    const entry = JSON.parse(formatEntry('info', 'm', { level: 'fake', service: 'fake', other: 1 }));
    assert.equal(entry.level, 'info');
    assert.equal(entry.service, SERVICE);
    assert.equal(entry.other, 1);
  });
});

describe('lib/metrics', () => {
  let app;
  before(async () => { app = await startApp(); });
  after(() => app.close());

  test('requests are counted by route template, not by URL', async () => {
    const labels = { method: 'GET', route: '/things/:id', status: '200' };
    const before = await count('http_requests_total', labels);
    await realFetch(`${app.base}/things/41`);
    await realFetch(`${app.base}/things/42`);
    assert.equal(await count('http_requests_total', labels), before + 2);
  });

  test('an error passed to next() keeps the full route template', async () => {
    const labels = { method: 'GET', route: '/things/:id/fail', status: '503' };
    const before = await count('http_requests_total', labels);
    assert.equal((await realFetch(`${app.base}/things/1/fail`)).status, 503);
    assert.equal(await count('http_requests_total', labels), before + 1);
  });

  test('unknown paths are "unmatched"; probes and scrapes are not counted', async () => {
    const before = await count('http_requests_total', { route: 'unmatched', status: '404' });
    await realFetch(`${app.base}/nope/123`);
    await realFetch(`${app.base}/health`);
    assert.equal(await count('http_requests_total', { route: 'unmatched', status: '404' }), before + 1);
    assert.equal(await count('http_requests_total', { route: 'unmatched', status: '200' }), 0);
  });

  test('/metrics serves the Prometheus text format with the service label and a 0.5 s bucket', async () => {
    await realFetch(`${app.base}/things/1`);
    const res = await realFetch(`${app.base}/metrics`);
    assert.equal(res.status, 200);
    assert.match(res.headers.get('content-type'), /text\/plain/);
    const body = await res.text();
    assert.match(body, new RegExp(`http_requests_total\\{[^}]*service="${SERVICE}"`));
    assert.match(body, /http_request_duration_seconds_bucket\{[^}]*le="0.5"/);
    assert.match(body, /process_cpu_seconds_total/);
  });
});
