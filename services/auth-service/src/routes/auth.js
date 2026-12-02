const router = require('express').Router();
const bcrypt = require('bcryptjs');
const jwt = require('jsonwebtoken');
const User = require('../models/User');
const events = require('../lib/events');
const { authenticate } = require('../lib/auth');
const { asyncHandler, httpError } = require('../lib/http');

function signToken(user) {
  return jwt.sign(
    { sub: user._id.toString(), role: user.role, name: user.name, email: user.email },
    process.env.JWT_SECRET,
    { expiresIn: process.env.JWT_EXPIRES_IN || '8h' }
  );
}

// Public self-registration always creates a patient account.
router.post(
  '/register',
  asyncHandler(async (req, res) => {
    const { name, email, password, phone, dateOfBirth, gender } = req.body || {};
    if (!name || !email || !password) throw httpError(400, 'name, email and password are required');
    if (password.length < 6) throw httpError(400, 'Password must be at least 6 characters');
    if (await User.exists({ email: email.toLowerCase() })) throw httpError(409, 'Email already registered');

    const user = await User.create({
      name,
      email,
      phone,
      role: 'patient',
      passwordHash: await bcrypt.hash(password, 10),
    });

    // patient-service creates the profile; notification-service sends the welcome email.
    events.publish('user.registered', {
      userId: user._id.toString(),
      name: user.name,
      email: user.email,
      phone: user.phone,
      role: user.role,
      dateOfBirth,
      gender,
    });

    res.status(201).json({ token: signToken(user), user: user.toPublic() });
  })
);

router.post(
  '/login',
  asyncHandler(async (req, res) => {
    const { email, password } = req.body || {};
    if (!email || !password) throw httpError(400, 'email and password are required');
    const user = await User.findOne({ email: email.toLowerCase() });
    if (!user || !(await bcrypt.compare(password, user.passwordHash))) {
      throw httpError(401, 'Invalid email or password');
    }
    if (!user.active) throw httpError(403, 'Account is deactivated');
    user.lastLoginAt = new Date();
    await user.save();
    res.json({ token: signToken(user), user: user.toPublic() });
  })
);

router.get(
  '/me',
  authenticate,
  asyncHandler(async (req, res) => {
    const user = await User.findById(req.user.id);
    if (!user) throw httpError(404, 'User not found');
    res.json(user.toPublic());
  })
);

router.post(
  '/change-password',
  authenticate,
  asyncHandler(async (req, res) => {
    const { currentPassword, newPassword } = req.body || {};
    if (!newPassword || newPassword.length < 6) throw httpError(400, 'New password must be at least 6 characters');
    const user = await User.findById(req.user.id);
    if (!user || !(await bcrypt.compare(currentPassword || '', user.passwordHash))) {
      throw httpError(401, 'Current password is incorrect');
    }
    user.passwordHash = await bcrypt.hash(newPassword, 10);
    await user.save();
    res.json({ ok: true });
  })
);

module.exports = router;
