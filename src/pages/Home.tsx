import { Navigate, useNavigate } from "react-router-dom";
import { useAuth } from "@/contexts/AuthContext";
import NoWorkspaceAccess from "@/components/NoWorkspaceAccess";
import { useCompanyProfile } from "@/hooks/useCompanyProfile";
import WorkflowCanvas from "@/components/dashboard/workflow/WorkflowCanvas";
import { Loader2, ArrowRight } from "lucide-react";
import { Button } from "@/components/ui/button";

export default function Home() {
  const { appUser, isSuperAdmin, isEmployee, loading } = useAuth();

  // Wait for user data to resolve before deciding which dashboard to show
  if (loading || !appUser) {
    return (
      <div className="flex items-center justify-center flex-1 py-20">
        <div className="flex flex-col items-center gap-3">
          <Loader2 className="w-8 h-8 animate-spin text-primary" />
          <span className="text-sm text-muted-foreground">Loading…</span>
        </div>
      </div>
    );
  }

  // Super Admin should always land inside the control-plane module shell
  if (isSuperAdmin) {
    return <Navigate to="/admin" replace />;
  }

  // Employee-role logins have no app access (the employee portal was removed)
  if (isEmployee) {
    return <NoWorkspaceAccess />;
  }

  return <TenantHome />;
}

function greeting(): string {
  const hour = new Date().getHours();
  if (hour < 12) return "Good morning";
  if (hour < 18) return "Good afternoon";
  return "Good evening";
}

function TenantHome() {
  const navigate = useNavigate();
  const { appUser } = useAuth();
  const { data: company } = useCompanyProfile();

  return (
    <div className="w-full px-4 sm:px-6 py-3 space-y-4 overflow-y-auto flex-1">
      {/* Premium Header */}
      <div className="premium-hero rounded-2xl border border-border/60 px-5 sm:px-6 py-2.5 animate-fade-in relative overflow-hidden">
        <div className="absolute inset-0 pointer-events-none opacity-[0.04] bg-[radial-gradient(circle_at_1px_1px,_hsl(var(--foreground))_1px,_transparent_0)] [background-size:24px_24px]" />
        <div className="relative flex flex-wrap items-center justify-between gap-4">
          <div className="min-w-0">
            <h1 className="text-lg sm:text-xl font-bold tracking-tight text-foreground truncate">
              {greeting()}
              {appUser?.first_name ? `, ${appUser.first_name}` : ""}
            </h1>
            <p className="text-xs text-muted-foreground mt-0.5 truncate">
              {company?.trading_name || "Your workspace"}
            </p>
          </div>
          <Button
            onClick={() => navigate("/dashboard")}
            variant="outline"
            size="sm"
            className="h-8 px-3 text-[13px] font-medium gap-1.5 shrink-0 bg-card [&_svg]:size-3.5"
          >
            Dashboard
            <ArrowRight className="text-muted-foreground" />
          </Button>
        </div>
      </div>

      {/* Workflow Navigation */}
      <WorkflowCanvas />
    </div>
  );
}
