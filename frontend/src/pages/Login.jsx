import { useState } from 'react';
import { Link, useNavigate } from 'react-router-dom';
import { useAuth } from '../auth';
import { ErrorBox } from '../components/ui';

const DEMO = [
  ['Admin', 'admin@hcm.local', 'admin123'],
  ['Reception', 'reception@hcm.local', 'reception123'],
  ['Doctor', 'ayesha@hcm.local', 'doctor123'],
];

export default function Login() {
  const { login } = useAuth();
  const navigate = useNavigate();
  const [form, setForm] = useState({ email: '', password: '' });
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);

  const submit = async (e) => {
    e.preventDefault();
    setBusy(true);
    setError('');
    try {
      await login(form.email, form.password);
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
            <div className="brand-sub">Patient & clinic management</div>
          </div>
        </div>
        <h1>Care, scheduled.</h1>
        <p>Book appointments, view your records and settle bills in one place. Staff can manage schedules, patients and billings.</p>
      </div>
      <form className="auth-card" onSubmit={submit}>
        <h2>Sign in</h2>
        <ErrorBox error={error} />
        <label>
          Email
          <input type="email" required autoFocus value={form.email} onChange={(e) => setForm({ ...form, email: e.target.value })} />
        </label>
        <label>
          Password
          <input type="password" required value={form.password} onChange={(e) => setForm({ ...form, password: e.target.value })} />
        </label>
        <button className="btn btn-primary btn-block" disabled={busy}>
          {busy ? 'Signing in…' : 'Sign in'}
        </button>
        <p className="muted center">
          New patient? <Link to="/register">Create an account</Link>
        </p>
        <div className="demo">
          <div className="demo-title">Demo accounts</div>
          {DEMO.map(([label, email, password]) => (
            <button type="button" key={email} className="chip" onClick={() => setForm({ email, password })}>
              {label}
            </button>
          ))}
        </div>
      </form>
    </div>
  );
}
