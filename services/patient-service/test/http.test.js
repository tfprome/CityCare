// lib/http.js: service-to-service calls and the shared error handling.
const { test, describe, before, after, mock } = require('node:test');
const assert = require('node:assert/strict');
const { log } = require('../src/lib/logger');

process.env.INTERNAL_API_KEY = 'test-internal-key';
const { callService, asyncHandler, errorHandler, httpError } = require('../src/lib/http');
const { serve } = require('./helpers');

// t.mock is restored automatically when each test ends.
describe('lib/http: callService', () => {
  test('sends the internal key and JSON, returns the parsed body', async (t) => {
    const fetchMock = t.mock.method(globalThis, 'fetch', async () => new Response(JSON.stringify({ id: 7 }), { status: 200 }));
    const data = await callService('http://svc/x', { method: 'POST', body: { a: 1 } });
    assert.deepEqual(data, { id: 7 });
    const [url, opts] = fetchMock.mock.calls[0].arguments;
    assert.equal(url, 'http://svc/x');
    assert.equal(opts.method, 'POST');
    assert.equal(opts.headers['x-internal-key'], 'test-internal-key');
    assert.equal(opts.body, '{"a":1}');
  });

  test('empty body -> null', async (t) => {
    t.mock.method(globalThis, 'fetch', async () => new Response('', { status: 200 }));
    assert.equal(await callService('http://svc/x'), null);
  });

  test('error status -> throws with that status and the remote error message', async (t) => {
    t.mock.method(globalThis, 'fetch', async () => new Response(JSON.stringify({ error: 'Not found' }), { status: 404 }));
    await assert.rejects(callService('http://svc/x'), (err) => {
      assert.equal(err.status, 404);
      assert.match(err.message, /GET http:\/\/svc\/x -> 404: Not found/);
      return true;
    });
  });

  test('timeout -> rejects (the caller decides what to do)', async (t) => {
    // A request that never answers. AbortSignal.timeout's timer is unref'd (Node 22), so a ref'd
    // timer keeps the event loop alive until the abort fires.
    t.mock.method(globalThis, 'fetch', (url, opts) => new Promise((_, reject) => {
      const keepAlive = setTimeout(() => {}, 5000);
      opts.signal.addEventListener('abort', () => { clearTimeout(keepAlive); reject(opts.signal.reason); });
    }));
    await assert.rejects(callService('http://svc/slow', { timeoutMs: 20 }), { name: 'TimeoutError' });
  });
});

describe('lib/http: errors', () => {
  let srv;
  before(async () => {
    // errorHandler logs 5xx errors; keep the test output clean.
    mock.method(log, 'error', () => {});
    srv = await serve((app) => {
      app.get('/expose', asyncHandler(async () => { throw httpError(409, 'Slot already booked'); }));
      app.get('/crash', asyncHandler(async () => { throw new Error('db password is wrong'); }));
      app.get('/ok', asyncHandler(async (req, res) => res.json({ ok: true })));
      app.use(errorHandler);
    });
  });
  after(async () => { await srv.close(); mock.restoreAll(); });

  test('httpError: status and message reach the client', async () => {
    const res = await srv.get('/expose');
    assert.equal(res.status, 409);
    assert.deepEqual(await res.json(), { error: 'Slot already booked' });
  });

  test('unexpected error: 500 without the internal message', async () => {
    const res = await srv.get('/crash');
    assert.equal(res.status, 500);
    assert.deepEqual(await res.json(), { error: 'Internal server error' });
  });

  test('asyncHandler passes a normal response through', async () => {
    const res = await srv.get('/ok');
    assert.equal(res.status, 200);
  });
});
