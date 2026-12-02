import { Link } from 'react-router-dom';
import { api, fmtDate, money, todayStr } from '../api';
import { useAuth } from '../auth';
import { Badge, BarList, Empty, ErrorBox, Spinner, StatCard, useFetch } from '../components/ui';

function AppointmentList({ items, showPatient, showDoctor }) {
  if (!items.length) return <Empty>No appointments.</Empty>;
  return (
    <ul className="list">
      {items.map((a) => (
        <li key={a.id} className="list-row">
          <div className="time-chip">
            <strong>{a.startTime}</strong>
            <span>{fmtDate(a.date).split(',')[0]}</span>
          </div>
          <div className="grow">
            <div className="strong">{showPatient ? a.patient.name : a.doctor.name}</div>
            <div className="muted small">
              {showDoctor && showPatient ? `${a.doctor.name} · ` : ''}
              {a.doctor.specialty} · {fmtDate(a.date)}
              {a.reason ? ` · ${a.reason}` : ''}
            </div>
          </div>
          <Badge status={a.status} />
        </li>
      ))}
    </ul>
  );
}

function PatientDashboard({ user }) {
  const appts = useFetch(() => api('/appointments?scope=upcoming'));
  const invoices = useFetch(() => api('/invoices?status=unpaid'));
  if (appts.loading || invoices.loading) return <Spinner />;
  const due = (invoices.data || []).reduce((s, i) => s + i.total, 0);
  return (
    <>
      <div className="page-head">
        <div>
          <h1>Hello, {user.name.split(' ')[0]}</h1>
          <p className="muted">Here's what's coming up.</p>
        </div>
        <Link to="/doctors" className="btn btn-primary">
          Book appointment
        </Link>
      </div>
      <ErrorBox error={appts.error || invoices.error} />
      <div className="stats">
        <StatCard label="Upcoming visits" value={appts.data?.length ?? 0} />
        <StatCard label="Unpaid invoices" value={invoices.data?.length ?? 0} tone="amber" />
        <StatCard label="Amount due" value={money(due)} tone="rose" />
      </div>
      <div className="card">
        <div className="card-head">
          <h2>Upcoming appointments</h2>
          <Link to="/appointments">View all</Link>
        </div>
        <AppointmentList items={(appts.data || []).slice(0, 5)} />
      </div>
    </>
  );
}

function DoctorDashboard({ user }) {
  const today = useFetch(() => api(`/appointments?date=${todayStr()}`));
  const upcoming = useFetch(() => api('/appointments?scope=upcoming'));
  if (today.loading || upcoming.loading) return <Spinner />;
  const t = today.data || [];
  return (
    <>
      <div className="page-head">
        <div>
          <h1>Good day, {user.name}</h1>
          <p className="muted">{fmtDate(todayStr())}</p>
        </div>
      </div>
      <ErrorBox error={today.error || upcoming.error} />
      <div className="stats">
        <StatCard label="Today's patients" value={t.filter((a) => a.status !== 'cancelled').length} />
        <StatCard label="Still waiting" value={t.filter((a) => a.status === 'booked').length} tone="amber" />
        <StatCard label="Seen today" value={t.filter((a) => a.status === 'completed').length} tone="green" />
        <StatCard label="Upcoming (all days)" value={upcoming.data?.length ?? 0} tone="blue" />
      </div>
      <div className="card">
        <div className="card-head">
          <h2>Today's schedule</h2>
          <Link to="/appointments">Open schedule</Link>
        </div>
        <AppointmentList items={[...t].sort((a, b) => a.startTime.localeCompare(b.startTime))} showPatient />
      </div>
    </>
  );
}

function StaffDashboard({ user }) {
  const stats = useFetch(() => api('/appointments/stats'));
  const billing = useFetch(() => (user.role === 'admin' ? api('/invoices/summary') : Promise.resolve(null)));
  const notif = useFetch(() => (user.role === 'admin' ? api('/notifications/stats') : Promise.resolve(null)));
  const upcoming = useFetch(() => api('/appointments?scope=upcoming'));
  if (stats.loading || upcoming.loading) return <Spinner />;
  const s = stats.data;
  return (
    <>
      <div className="page-head">
        <div>
          <h1>Clinic overview</h1>
          <p className="muted">{fmtDate(todayStr())}</p>
        </div>
        <Link to="/doctors" className="btn btn-primary">
          New booking
        </Link>
      </div>
      <ErrorBox error={stats.error || billing.error || upcoming.error} />
      {s && (
        <div className="stats">
          <StatCard label="Appointments today" value={s.today.total} hint={`${s.today.pending} waiting · ${s.today.completed} seen`} />
          <StatCard label="Active doctors" value={s.activeDoctors} tone="blue" />
          {billing.data && <StatCard label="Revenue collected" value={money(billing.data.collected)} hint={`${billing.data.paidCount} paid invoices`} tone="green" />}
          {billing.data && <StatCard label="Outstanding" value={money(billing.data.outstanding)} hint={`${billing.data.unpaidCount} unpaid · ${billing.data.overdueCount} overdue`} tone="rose" />}
        </div>
      )}
      <div className="grid-2 gap">
        <div className="card">
          <div className="card-head">
            <h2>Next appointments</h2>
            <Link to="/appointments">View all</Link>
          </div>
          <AppointmentList items={(upcoming.data || []).slice(0, 6)} showPatient showDoctor />
        </div>
        <div className="stack">
          {s && (
            <div className="card">
              <h2>Visits by specialty</h2>
              {s.bySpecialty.length ? <BarList rows={s.bySpecialty} labelKey="specialty" valueKey="count" /> : <Empty>No visits yet.</Empty>}
            </div>
          )}
          {s && (
            <div className="card">
              <h2>Appointment status</h2>
              <div className="status-grid">
                {['booked', 'completed', 'cancelled', 'no_show'].map((k) => (
                  <div key={k}>
                    <Badge status={k} />
                    <div className="big">{s.byStatus[k] || 0}</div>
                  </div>
                ))}
              </div>
            </div>
          )}
          {notif.data && (
            <div className="card">
              <h2>Notification service</h2>
              <p className="muted small">Events processed in the background by the Python notification worker.</p>
              <div className="status-grid">
                <div>
                  <span className="muted small">Total</span>
                  <div className="big">{notif.data.total}</div>
                </div>
                <div>
                  <span className="muted small">Emails sent</span>
                  <div className="big">{notif.data.emailStatus.sent || 0}</div>
                </div>
                <div>
                  <span className="muted small">Email failures</span>
                  <div className="big">{notif.data.emailStatus.failed || 0}</div>
                </div>
              </div>
            </div>
          )}
        </div>
      </div>
    </>
  );
}

export default function Dashboard() {
  const { user } = useAuth();
  if (user.role === 'patient') return <PatientDashboard user={user} />;
  if (user.role === 'doctor') return <DoctorDashboard user={user} />;
  return <StaffDashboard user={user} />;
}
