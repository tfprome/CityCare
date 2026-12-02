import { useState } from 'react';
import { api, fmtDate } from '../api';
import { Badge, Empty, ErrorBox, Modal, Spinner, useFetch } from '../components/ui';

const EMPTY = { name: '', email: '', phone: '', password: '', role: 'doctor', specialty: '', fee: '', bio: '', workStart: '09:00', workEnd: '17:00', slotMinutes: 30 };

function CreateModal({ onClose, onCreated }) {
  const [f, setF] = useState(EMPTY);
  const [error, setError] = useState('');
  const set = (k) => (e) => setF({ ...f, [k]: e.target.value });

  const submit = async (e) => {
    e.preventDefault();
    setError('');
    try {
      await api('/users', {
        method: 'POST',
        body: {
          name: f.name,
          email: f.email,
          phone: f.phone,
          password: f.password,
          role: f.role,
          doctorProfile:
            f.role === 'doctor'
              ? { specialty: f.specialty, fee: Number(f.fee), bio: f.bio, workStart: f.workStart, workEnd: f.workEnd, slotMinutes: Number(f.slotMinutes) }
              : undefined,
        },
      });
      onCreated(`${f.name} added. A welcome email has been sent.`);
    } catch (err) {
      setError(err.message);
    }
  };

  return (
    <Modal title="Add staff member" onClose={onClose} wide>
      <form onSubmit={submit}>
        <ErrorBox error={error} />
        <div className="chips">
          {['doctor', 'receptionist', 'admin'].map((r) => (
            <button type="button" key={r} className={`chip ${f.role === r ? 'active' : ''}`} onClick={() => setF({ ...f, role: r })}>
              {r}
            </button>
          ))}
        </div>
        <div className="grid-2">
          <label>
            Full name
            <input required value={f.name} onChange={set('name')} placeholder={f.role === 'doctor' ? 'Dr. …' : ''} />
          </label>
          <label>
            Email
            <input type="email" required value={f.email} onChange={set('email')} />
          </label>
          <label>
            Phone
            <input value={f.phone} onChange={set('phone')} />
          </label>
          <label>
            Temporary password
            <input required minLength={6} value={f.password} onChange={set('password')} />
          </label>
        </div>
        {f.role === 'doctor' && (
          <>
            <h3>Practice details</h3>
            <div className="grid-2">
              <label>
                Specialty
                <input required value={f.specialty} onChange={set('specialty')} placeholder="e.g. Orthopedics" />
              </label>
              <label>
                Consultation fee (BDT)
                <input required type="number" min="0" value={f.fee} onChange={set('fee')} />
              </label>
              <label>
                Work starts
                <input type="time" value={f.workStart} onChange={set('workStart')} />
              </label>
              <label>
                Work ends
                <input type="time" value={f.workEnd} onChange={set('workEnd')} />
              </label>
            </div>
            <label>
              Slot length
              <select value={f.slotMinutes} onChange={set('slotMinutes')}>
                {[10, 15, 20, 30, 45, 60].map((m) => (
                  <option key={m} value={m}>
                    {m} minutes
                  </option>
                ))}
              </select>
            </label>
            <label>
              Bio
              <textarea rows={2} value={f.bio} onChange={set('bio')} />
            </label>
          </>
        )}
        <div className="modal-actions">
          <button type="button" className="btn btn-ghost" onClick={onClose}>
            Cancel
          </button>
          <button className="btn btn-primary">Create account</button>
        </div>
      </form>
    </Modal>
  );
}

export default function Staff() {
  const [role, setRole] = useState('');
  const [creating, setCreating] = useState(false);
  const [flash, setFlash] = useState('');
  const [error, setError] = useState('');
  const users = useFetch(() => api(`/users${role ? `?role=${role}` : ''}`), [role]);

  const toggle = async (u) => {
    setError('');
    try {
      await api(`/users/${u.id}/status`, { method: 'PATCH', body: { active: !u.active } });
      users.reload();
    } catch (e) {
      setError(e.message);
    }
  };

  return (
    <>
      <div className="page-head">
        <div>
          <h1>Staff & users</h1>
          <p className="muted">All accounts across the clinic. New doctors show up in booking right away.</p>
        </div>
        <button className="btn btn-primary" onClick={() => setCreating(true)}>
          Add staff
        </button>
      </div>
      <div className="chips">
        {['', 'admin', 'doctor', 'receptionist', 'patient'].map((r) => (
          <button key={r} className={`chip ${role === r ? 'active' : ''}`} onClick={() => setRole(r)}>
            {r || 'all'}
          </button>
        ))}
      </div>
      {flash && (
        <div className="alert alert-success" onClick={() => setFlash('')}>
          {flash}
        </div>
      )}
      <ErrorBox error={users.error || error} />
      <div className="card no-pad">
        {users.loading ? (
          <Spinner />
        ) : !users.data?.length ? (
          <Empty>No users.</Empty>
        ) : (
          <div className="table-wrap">
            <table>
              <thead>
                <tr>
                  <th>Name</th>
                  <th>Role</th>
                  <th>Email</th>
                  <th>Joined</th>
                  <th>Status</th>
                  <th />
                </tr>
              </thead>
              <tbody>
                {users.data.map((u) => (
                  <tr key={u.id}>
                    <td>
                      <div className="strong">{u.name}</div>
                      {u.doctorProfile && <div className="muted small">{u.doctorProfile.specialty}</div>}
                    </td>
                    <td>
                      <span className="role">{u.role}</span>
                    </td>
                    <td>{u.email}</td>
                    <td className="muted">{fmtDate(u.createdAt)}</td>
                    <td>
                      <Badge status={u.active ? 'active' : 'inactive'} />
                    </td>
                    <td className="actions">
                      <button className="btn btn-ghost btn-sm" onClick={() => toggle(u)}>
                        {u.active ? 'Deactivate' : 'Activate'}
                      </button>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </div>
      {creating && (
        <CreateModal
          onClose={() => setCreating(false)}
          onCreated={(msg) => {
            setCreating(false);
            setFlash(msg);
            users.reload();
          }}
        />
      )}
    </>
  );
}
