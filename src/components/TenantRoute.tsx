import { Navigate, Outlet } from "react-router-dom";
import { useAuth } from "@/contexts/AuthContext";
import NoWorkspaceAccess from "@/components/NoWorkspaceAccess";

/**
 * Blocks Super Admin from accessing tenant business modules (control-plane only)
 * and Employee-role logins, which have no app access since the employee
 * portal was removed.
 */
export default function TenantRoute() {
  const { isSuperAdmin, isEmployee, loading, appUser } = useAuth();

  if (loading || !appUser) return null;

  if (isSuperAdmin) {
    return <Navigate to="/home" replace />;
  }

  if (isEmployee) {
    return <NoWorkspaceAccess />;
  }

  return <Outlet />;
}
