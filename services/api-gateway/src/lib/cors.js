// CORS: which other websites may call the API from a browser (#661121).
// The browser calls /api on the frontend's own origin (nginx in Docker and k3s, the Vite proxy in
// dev), so no other site needs to: CORS_ORIGIN unset or empty means no cross-origin access at all.
// A comma-separated list of exact origins (https://app.example) opens it to those sites only.
// "*" is refused: with credentials it would let any website call the API as the logged-in user.
function corsOptions(value = '') {
  const origins = value.split(',').map((o) => o.trim()).filter(Boolean);
  if (origins.includes('*')) throw new Error('CORS_ORIGIN must list exact origins, not "*"');
  return origins.length ? { origin: origins, credentials: true } : { origin: false };
}

module.exports = { corsOptions };
