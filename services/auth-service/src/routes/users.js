const router = require('express').Router();
const bcrypt = require('bcryptjs');
const User = require('../models/User');
const events = require('../lib/events');
const { authenticate, authorize } = require('../lib/auth');
const { asyncHandler, httpError } = require('../lib/http');

router.use(authenticate, authorize('admin'));

router.get(
  '/',
  asyncHandler(async (req, res) => {
    const filter = req.query.role ? { role: req.query.role } : {};
    const users = await User.find(filter).sort({ createdAt: -1 });
    res.json(users.map((u) => u.toPublic()));
  })
);

// Admin creates staff accounts (doctors, receptionists, admins).
router.post(
  '/',
  asyncHandler(async (req, res) => {
    const { name, email, password, phone, role, doctorProfile } = req.body || {};
    if (!name || !email || !password || !role) throw httpError(400, 'name, email, password and role are required');
    if (!['admin', 'doctor', 'receptionist'].includes(role)) throw httpError(400, 'Invalid staff role');
    if (role === 'doctor' && (!doctorProfile?.specialty || doctorProfile?.fee == null)) {
      throw httpError(400, 'Doctors need a specialty and a consultation fee');
    }
    if (await User.exists({ email: email.toLowerCase() })) throw httpError(409, 'Email already registered');

    const user = await User.create({
      name,
      email,
      phone,
      role,
      passwordHash: await bcrypt.hash(password, 10),
      doctorProfile: role === 'doctor' ? doctorProfile : undefined,
    });

    // appointment-service listens for doctors and adds them to its schedule tables.
    events.publish('user.registered', { userId: user._id.toString(), ...user.toPublic() });
    res.status(201).json(user.toPublic());
  })
);

router.patch(
  '/:id/status',
  asyncHandler(async (req, res) => {
    const user = await User.findById(req.params.id);
    if (!user) throw httpError(404, 'User not found');
    if (user._id.toString() === req.user.id) throw httpError(400, 'You cannot deactivate yourself');
    user.active = Boolean(req.body?.active);
    await user.save();
    events.publish('user.status_changed', { userId: user._id.toString(), role: user.role, active: user.active });
    res.json(user.toPublic());
  })
);

module.exports = router;
