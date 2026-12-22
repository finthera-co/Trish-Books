import { useNavigate } from "react-router-dom";
import { useAuth } from "@/contexts/AuthContext";
import BrandMark from "@/components/BrandMark";
import { Button } from "@/components/ui/button";

/**
 * Shown to Employee-role logins. The employee self-service portal was
 * removed, and this role has no access to the business app, so the
 * account has nothing to open until an admin assigns another role.
 */
export default function NoWorkspaceAccess() {
  const { signOut } = useAuth();
  const navigate = useNavigate();

  return (
    <div className="flex min-h-screen items-center justify-center bg-background px-6">
      <div className="flex max-w-sm flex-col items-center gap-4 text-center">
        <BrandMark className="h-12 w-12 rounded-xl" />
        <h1 className="text-lg font-semibold">No workspace access</h1>
        <p className="text-sm text-muted-foreground">
          Your login doesn't have access to any part of the app. Ask your company admin to assign you a role.
        </p>
        <Button
          variant="outline"
          onClick={async () => {
            await signOut();
            navigate("/login", { replace: true });
          }}
        >
          Sign out
        </Button>
      </div>
    </div>
  );
}
