const mongoose = require('mongoose');

const doctorProfileSchema = new mongoose.Schema(
  {
    specialty: { type: String, required: true },
    fee: { type: Number, required: true, min: 0 },
    bio: String,
    workStart: { type: String, default: '09:00' },
    workEnd: { type: String, default: '17:00' },
    slotMinutes: { type: Number, default: 30 },
  },
  { _id: false }
);

const userSchema = new mongoose.Schema(
  {
    name: { type: String, required: true, trim: true },
    email: { type: String, required: true, unique: true, lowercase: true, trim: true },
    passwordHash: { type: String, required: true },
    role: { type: String, enum: ['admin', 'doctor', 'receptionist', 'patient'], default: 'patient' },
    phone: String,
    active: { type: Boolean, default: true },
    lastLoginAt: Date,
    doctorProfile: doctorProfileSchema,
  },
  { timestamps: true }
);

userSchema.methods.toPublic = function () {
  return {
    id: this._id.toString(),
    name: this.name,
    email: this.email,
    role: this.role,
    phone: this.phone,
    active: this.active,
    doctorProfile: this.doctorProfile,
    createdAt: this.createdAt,
  };
};

module.exports = mongoose.model('User', userSchema);
