# 12 — Admin, tenancy, settings, shell

## Routes & pages
- Public: `/` Landing (4k L, marketing), `/login`, `/signup` (application form), `/get-started` PlanRequest,
  `/reset-password`, `/onboarding` (Google OAuth → `provision-google-user`).
- Shell: `/home` Home (workflow map following the accounting cycle), `/dashboard` DashboardOverview
  (`dashboard/*`, `useDashboardMetrics`, `useKpiPreferences`), `/notifications`, `/profile`.
- Super Admin `/admin/*`: tenants, signup-requests, company-admins (UsersPage), users (SuperAdminUsers), analytics,
  audit-logs, error-logs, subscriptions, storage.
- Tenant admin `/settings/*`: general (SettingsPage + `MfaCard`, `StorageUsageCard`), users, account-mapping,
  classes-locations, posting-profiles (`posting-profiles/PostingProfileForm`, `resolve-posting-profile`), tax.
- Guards: `ProtectedRoute` (auth + MFA step-up + email gate), `TenantRoute` (Employee role → `NoWorkspaceAccess`), `SuperAdminRoute`.
- Layout: `layout/AppLayout`, `GlobalTopNav`, `NavRail` (module flyout, ⌘B), `AppsSidebar`, `ModuleLayout`,
  `GlobalSearchBar`, `windows/WindowManager`. Nav config `src/config/modules.ts`.

## Data model
`tenants` (`deleted_at` archive, plan), `users` (`auth_user_id` unique, `role_id`, `status`. `last_login_at`/`login_count`
are dead columns, so use the session's `last_sign_in_at`), `roles`, `user_permissions`, `subscription_plans`
(`features_json`: modules, companies, invoice_cap, `storage_bytes`), `signup_requests` (the only public INSERT policy),
`company_profiles`, `tenant_storage_usage`, `tenant_deletion_log`, `audit_logs`, `system_error_logs`, `notifications`,
`posting_profiles`, `rate_limit_counters`, `tenant_number_counters`.

## Flows
- **Signup** = application. Super Admin approves → `review-signup-request` → `provision-tenant` → set-password link
  emailed via Resend (link shown in UI if email fails). No password is collected or stored. Guarded against double-approve.
- **Users**: `create-user`, `update-user` edge fns (service role, rate-limited). Self-edit via `update_my_profile` RPC only.
- **MFA**: TOTP via `useMfa.ts`. Enforced in `ProtectedRoute` (aal1 + verified factor → `MfaChallenge`). Opt-in per user.
- **Hard delete**: archive first, then "Delete Forever" → `delete-tenant` → `hard_delete_tenant` (service role,
  fail-closed purge). New child tables without `tenant_id` must be added to `c_child_specs`.
- **Storage quota**: `storage-quota-reconcile` (6h cron, needs vault secret) sums 5 private buckets → notifications at 80/100%.
- Tenant settings save must `.select("id")` and fail on 0 rows (RLS silent no-op history).
- Provisioning paths no longer seed a COA (only OBE 3900).

## Pending config (no local token): service-level password min 8 + HIBP, CAPTCHA, the Confirm-email toggle
(enabling it breaks nothing now that signup is server-side, but verify first).
