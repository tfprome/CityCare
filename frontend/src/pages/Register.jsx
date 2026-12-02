import { useState } from 'react';
import { Link, useNavigate } from 'react-router-dom';
import { useAuth } from '../auth';
import { ErrorBox } from '../components/ui';

export default function Register() {
  const { register } = useAuth();
  const navigate = useNavigate();
  const [form, setForm] = useState({ name: '', email: '', phone: '', dateOfBirth: '', gender: '', password: '' });
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);
  const set = (k) => (e) => setForm({ ...form, [k]: e.target.value });

  const submit = async (e) => {
    e.preventDefault();
    setBusy(true);
    setError('');
    try {
      await register(form);
      navigate('/');
    } catch (err) {
      setError(err.message);
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className="auth-page">
      <div className="auth-hero">
        <div className="brand brand-lg">
          <span className="brand-mark">+</span>
          <div>
            <div className="brand-name">CityCare Clinic</div>
            <div className="brand-sub">Patient registration</div>
          </div>
        </div>
        <h1>Your health file, online.</h1>
        <p>Registering opens your medical file. You'll get a welcome email, and you can book your first visit straight away.</p>
      </div>
      <form className="auth-card" onSubmit={submit}>
        <h2>Create patient account</h2>
        <ErrorBox error={error} />
        <label>
          Full name
          <input required value={form.name} onChange={set('name')} />
        </label>
        <label>
          Email
          <input type="email" required value={form.email} onChange={set('email')} />
        </label>
        <div className="grid-2">
          <label>
            Phone
            <input value={form.phone} onChange={set('phone')} placeholder="01XXXXXXXXX" />
          </label>
          <label>
            Date of birth
            <input type="date" value={form.dateOfBirth} onChange={set('dateOfBirth')} />
          </label>
        </div>
        <label>
          Gender
          <select value={form.gender} onChange={set('gender')}>
            <option value="">Prefer not to say</option>
            <option value="female">Female</option>
            <option value="male">Male</option>
            <option value="other">Other</option>
          </select>
        </label>
        <label>
          Password
          <input type="password" required minLength={6} value={form.password} onChange={set('password')} />
        </label>
        <button className="btn btn-primary btn-block" disabled={busy}>
          {busy ? 'Creating account…' : 'Create account'}
        </button>
        <p className="muted center">
          Already registered? <Link to="/login">Sign in</Link>
        </p>
      </form>
    </div>
  );
}
