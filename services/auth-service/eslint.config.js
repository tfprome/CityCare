// ESLint flat config (ESLint 9+). Run with `npm run lint`; CI runs it in the Dockerfile's test stage.
// The recommended rules only: they catch real mistakes (undefined names, unused code, unreachable
// branches) without arguing about style.
const js = require('@eslint/js');
const globals = require('globals');

module.exports = [
  { ignores: ['node_modules/', 'reports/', 'coverage/'] },
  js.configs.recommended,
  {
    languageOptions: { ecmaVersion: 2024, sourceType: 'commonjs', globals: globals.node },
    rules: {
      // Express needs the 4-argument error handler signature even when `next` is unused: name it _next.
      // ignoreRestSiblings: `const { secret, ...rest } = obj` is how a field is left out of a response.
      'no-unused-vars': ['error', { argsIgnorePattern: '^_', caughtErrors: 'none', ignoreRestSiblings: true }],
    },
  },
];
