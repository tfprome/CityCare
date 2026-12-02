import { useEffect, useState } from 'react';
import { NavLink, Outlet, useNavigate } from 'react-router-dom';
import { api } from '../api';
import { useAuth } from '../auth';

const NAV = {
  patient: [
    ['/', 'Dashboard'],
    ['/doctors', 'Find a Doctor'],
    ['/appointments', 'My Appointments'],
    ['/records', 'Medical Records'],
    ['/billing', 'Billing'],
  ],
  doctor: [
    ['/', 'Dashboard'],
    ['/appointments', 'My Schedule'],
    ['/patients', 'Patients'],
  ],
  receptionist: [
    ['/', 'Dashboard'],
    ['/doctors', 'Book Appointment'],
    ['/appointments', 'Appointments'],
    ['/patients', 'Patients'],
    ['/billing', 'Billing'],
  ],
  admin: [
    ['/', 'Dashboard'],
    ['/appointments', 'Appointments'],
    ['/doctors', 'Doctors'],
    ['/patients', 'Patients'],
    ['/billing', 'Billing'],
    ['/staff', 'Staff & Users'],
  ],
};

export default function Layout() {
  const { user, logout } = useAuth();
  const navigate = useNavigate();
  const [unread, setUnread] = useState(0);
  const [menuOpen, setMenuOpen] = useState(false);

  useEffect(() => {
    let alive = true;
    const poll = () => api('/notifications/unread-count').then((r) => alive && setUnread(r.count)).catch(() => {});
    poll();
    const id = setInterval(poll, 15000);
    window.addEventListener('notifications:changed', poll);
    return () => {
      alive = false;
      clearInterval(id);
      window.removeEventListener('notifications:changed', poll);
    };
  }, []);

  return (
    <div className="shell">
      <aside className={`sidebar ${menuOpen ? 'open' : ''}`}>
        <div className="brand">
          <span className="brand-mark">+</span>
          <div>
            <div className="brand-name">CityCare</div>
            <div className="brand-sub">Clinic Management</div>
          </div>
        </div>
        <nav onClick={() => setMenuOpen(false)}>
          {NAV[user.role].map(([to, label]) => (
            <NavLink key={to} to={to} end={to === '/'} className="nav-link">
              {label}
            </NavLink>
          ))}
          <NavLink to="/notifications" className="nav-link">
            Notifications {unread > 0 && <span className="pill">{unread}</span>}
          </NavLink>
        </nav>
        <div className="sidebar-foot">
          <div className="me">
            <div className="avatar">{user.name[0]}</div>
            <div>
              <div className="me-name">{user.name}</div>
              <div className="me-role">{user.role}</div>
            </div>
          </div>
          <button
            className="btn btn-ghost btn-block"
            onClick={() => {
              logout();
              navigate('/login');
            }}
          >
            Sign out
          </button>
        </div>
      </aside>
      <div className="main">
        <header className="topbar">
          <button className="icon-btn menu-btn" onClick={() => setMenuOpen((o) => !o)} aria-label="Menu">
            ☰
          </button>
          <div className="topbar-spacer" />
          <button className="bell" onClick={() => navigate('/notifications')} aria-label="Notifications">
            🔔{unread > 0 && <span className="bell-dot">{unread > 9 ? '9+' : unread}</span>}
          </button>
        </header>
        <main className="content">
          <Outlet />
        </main>
      </div>
    </div>
  );
}
