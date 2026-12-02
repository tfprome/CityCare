import { Navigate, Route, Routes } from 'react-router-dom';
import { useAuth } from './auth';
import Layout from './components/Layout';
import { Spinner } from './components/ui';
import Login from './pages/Login';
import Register from './pages/Register';
import Dashboard from './pages/Dashboard';
import Doctors from './pages/Doctors';
import Appointments from './pages/Appointments';
import Records from './pages/Records';
import Patients from './pages/Patients';
import Billing from './pages/Billing';
import Notifications from './pages/Notifications';
import Staff from './pages/Staff';

function RequireAuth({ roles, children }) {
  const { user } = useAuth();
  if (!user) return <Navigate to="/login" replace />;
  if (roles && !roles.includes(user.role)) return <Navigate to="/" replace />;
  return children;
}

export default function App() {
  const { user, loading } = useAuth();
  if (loading) return <div className="center-screen"><Spinner /></div>;

  return (
    <Routes>
      <Route path="/login" element={user ? <Navigate to="/" /> : <Login />} />
      <Route path="/register" element={user ? <Navigate to="/" /> : <Register />} />
      <Route element={<RequireAuth><Layout /></RequireAuth>}>
        <Route index element={<Dashboard />} />
        <Route path="doctors" element={<RequireAuth roles={['patient', 'receptionist', 'admin']}><Doctors /></RequireAuth>} />
        <Route path="appointments" element={<Appointments />} />
        <Route path="records" element={<RequireAuth roles={['patient']}><Records /></RequireAuth>} />
        <Route path="patients" element={<RequireAuth roles={['doctor', 'receptionist', 'admin']}><Patients /></RequireAuth>} />
        <Route path="billing" element={<RequireAuth roles={['patient', 'receptionist', 'admin']}><Billing /></RequireAuth>} />
        <Route path="staff" element={<RequireAuth roles={['admin']}><Staff /></RequireAuth>} />
        <Route path="notifications" element={<Notifications />} />
      </Route>
      <Route path="*" element={<Navigate to="/" />} />
    </Routes>
  );
}
