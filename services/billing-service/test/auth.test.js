// lib/auth.js: JWT check, role check and the internal (service-to-service) key.
const { test, describe, before, after } = require('node:test');
const assert = require('node:assert/strict');
const jwt = require('jsonwebtoken');

process.env.JWT_SECRET = 'test-secret';
process.env.INTERNAL_API_KEY = 'test-internal-key';
const { authenticate, authorize, internalOnly } = require('../src/lib/auth');
const { serve } = require('./helpers');

const token = (claims, opts = {}) => jwt.sign(claims, process.env.JWT_SECRET, { expiresIn: '5m', ...opts });
const bearer = (t) => ({ authorization: `Bearer ${t}` });

describe('lib/auth', () => {
  let srv;
  before(async () => {
    srv = await serve((app) => {
      app.get('/me', authenticate, (req, res) => res.json(req.user));
      app.get('/admin', authenticate, authorize('admin'), (req, res) => res.json({ ok: true }));
      app.get('/internal', internalOnly, (req, res) => res.json({ ok: true }));
    });
  });
  after(() => srv.close());

  test('no token -> 401', async () => {
    const res = await srv.get('/me');
    assert.equal(res.status, 401);
    assert.equal((await res.json()).error, 'Missing bearer token');
  });

  test('a header that is not "Bearer <token>" -> 401', async () => {
    const res = await srv.get('/me', { authorization: 'Basic abc' });
    assert.equal(res.status, 401);
  });

  test('valid token -> 200 and req.user from the claims', async () => {
    const t = token({ sub: 'u1', role: 'patient', name: 'Pat', email: 'p@x.test' });
    const res = await srv.get('/me', bearer(t));
    assert.equal(res.status, 200);
    assert.deepEqual(await res.json(), { id: 'u1', role: 'patient', name: 'Pat', email: 'p@x.test' });
  });

  test('token signed with another secret -> 401', async () => {
    const t = jwt.sign({ sub: 'u1', role: 'admin' }, 'wrong-secret');
    const res = await srv.get('/me', bearer(t));
    assert.equal(res.status, 401);
    assert.equal((await res.json()).error, 'Invalid or expired token');
  });

  test('expired token -> 401', async () => {
    const t = token({ sub: 'u1', role: 'admin' }, { expiresIn: -10 });
    const res = await srv.get('/me', bearer(t));
    assert.equal(res.status, 401);
  });

  test('authorize: allowed role -> 200, other role -> 403', async () => {
    assert.equal((await srv.get('/admin', bearer(token({ sub: 'a', role: 'admin' })))).status, 200);
    assert.equal((await srv.get('/admin', bearer(token({ sub: 'p', role: 'patient' })))).status, 403);
  });

  test('internalOnly: right key -> 200, missing or wrong key -> 403', async () => {
    assert.equal((await srv.get('/internal', { 'x-internal-key': 'test-internal-key' })).status, 200);
    assert.equal((await srv.get('/internal')).status, 403);
    assert.equal((await srv.get('/internal', { 'x-internal-key': 'nope' })).status, 403);
  });
});
