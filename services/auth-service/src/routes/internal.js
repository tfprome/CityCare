// Service-to-service endpoints (blocked at the gateway, guarded by the internal key).
const router = require('express').Router();
const User = require('../models/User');
const { internalOnly } = require('../lib/auth');
const { asyncHandler, httpError } = require('../lib/http');

router.use(internalOnly);

router.get(
  '/users',
  asyncHandler(async (req, res) => {
    const filter = req.query.role ? { role: req.query.role } : {};
    const users = await User.find(filter);
    res.json(users.map((u) => u.toPublic()));
  })
);

router.get(
  '/users/:id',
  asyncHandler(async (req, res) => {
    const user = await User.findById(req.params.id).catch(() => null);
    if (!user) throw httpError(404, 'User not found');
    res.json(user.toPublic());
  })
);

module.exports = router;
