-- Ledgers (accounts) can never be deleted by a user — only deactivated.
--
-- 1. Split the tenant "manage" policy (FOR ALL) into SELECT/INSERT/UPDATE so
--    RLS no longer grants DELETE.
-- 2. Revoke the DELETE privilege from anon/authenticated so a direct API
--    delete fails loudly ("permission denied") instead of silently matching
--    zero rows.
--
-- Unaffected: ON DELETE CASCADE from tenants (RI actions run as the table
-- owner) and service_role maintenance paths.

DROP POLICY IF EXISTS "Authorized users can manage accounts" ON public.accounts;

CREATE POLICY "Authorized users can insert accounts" ON public.accounts
  FOR INSERT
  WITH CHECK (tenant_id = (SELECT public.get_user_tenant_id()));

CREATE POLICY "Authorized users can update accounts" ON public.accounts
  FOR UPDATE
  USING (tenant_id = (SELECT public.get_user_tenant_id()))
  WITH CHECK (tenant_id = (SELECT public.get_user_tenant_id()));

-- Old FOR ALL policy also covered SELECT; the existing
-- "Users can view own tenant accounts" policy already grants that.

REVOKE DELETE ON public.accounts FROM anon, authenticated;
