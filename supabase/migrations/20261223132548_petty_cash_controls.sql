-- Petty cash controls (2026-12-23), second half of the production-readiness work.
--
--   1. Amount integrity: CHECK constraints (no negative lines, top-ups, floats).
--   2. Authorization: every petty cash write needs edit access to Banking.
--      * pc_assert_can_write() (mirrors can_write_banking(), which mirrors the
--        frontend's useMyPermissions().canEdit("banking")) is injected as the first
--        statement of every SECURITY DEFINER petty cash RPC that writes.
--      * The "manage" RLS policies are replaced with per-command write policies that
--        add can_write_banking(). Read policies are untouched.
--   3. Approval trail + segregation of duties:
--      * petty_cash_vouchers.approved_by (backfilled from the posting entry's author).
--      * petty_cash_accounts.require_separate_approver (per fund, default off: the
--        only live tenant has one user). Only admin roles may change it.
--      * prepared_by is forced to the real caller on INSERT and frozen afterwards,
--        so it cannot be spoofed to dodge the rule.
--   4. Reversal of posted top-ups/replenishments (reverse_pcr) and counts
--      (reverse_pc_count), following the platform reversal model.
--   5. post_pc_transfer: fund-to-fund transfer as one locked transaction (was two
--      client-side writes with a client-side balance check).
--   6. post_pc_opening_float: Dr fund / Cr Opening Balance Equity, admin only, one
--      live opening per fund. For funds whose float predates the system.
--   7. Guard on petty_cash_accounts: no relinking or deleting a fund with history.

-- ─────────────────────────────────────────────────────────────────────────────
-- 1. Amount integrity
-- ─────────────────────────────────────────────────────────────────────────────

ALTER TABLE public.petty_cash_voucher_lines
  ADD CONSTRAINT pcv_lines_amount_positive CHECK (amount > 0);
ALTER TABLE public.petty_cash_vouchers
  ADD CONSTRAINT pcv_total_nonnegative CHECK (total_amount >= 0);
ALTER TABLE public.petty_cash_replenishments
  ADD CONSTRAINT pcr_amount_positive CHECK (amount > 0);
ALTER TABLE public.petty_cash_count_denominations
  ADD CONSTRAINT pcc_denom_valid CHECK (denomination > 0 AND subtotal >= 0);
ALTER TABLE public.petty_cash_accounts
  ADD CONSTRAINT pca_float_nonnegative CHECK (float_amount >= 0);

ALTER TABLE public.petty_cash_counts DROP CONSTRAINT petty_cash_counts_status_check;
ALTER TABLE public.petty_cash_counts
  ADD CONSTRAINT petty_cash_counts_status_check
  CHECK (status = ANY (ARRAY['draft'::text, 'posted'::text, 'cancelled'::text, 'reversed'::text]));

-- ─────────────────────────────────────────────────────────────────────────────
-- 2. Columns
-- ─────────────────────────────────────────────────────────────────────────────

ALTER TABLE public.petty_cash_vouchers
  ADD COLUMN approved_by uuid REFERENCES public.users(id) ON DELETE SET NULL;
ALTER TABLE public.petty_cash_accounts
  ADD COLUMN require_separate_approver boolean NOT NULL DEFAULT false;

-- Backfill: whoever posted the voucher's entry approved it.
UPDATE public.petty_cash_vouchers v
SET approved_by = je.created_by
FROM public.journal_entries je
WHERE je.id = v.journal_entry_id
  AND v.approved_by IS NULL
  AND je.created_by IS NOT NULL;

-- ─────────────────────────────────────────────────────────────────────────────
-- 3. Helpers
-- ─────────────────────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.pc_current_user_id()
RETURNS uuid
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
  SELECT id FROM public.users WHERE auth_user_id = auth.uid() LIMIT 1;
$function$;
REVOKE ALL ON FUNCTION public.pc_current_user_id() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.pc_current_user_id() TO authenticated, service_role;

-- End users need edit access to Banking. Service role / postgres contexts pass
-- (same test as assert_tenant_access).
CREATE OR REPLACE FUNCTION public.pc_assert_can_write()
RETURNS void
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
BEGIN
  IF coalesce(auth.role(), '') IN ('anon', 'authenticated')
     OR coalesce(current_setting('role', true), 'none') IN ('anon', 'authenticated') THEN
    IF NOT public.can_write_banking() THEN
      RAISE EXCEPTION 'NOT_AUTHORIZED: petty cash changes need edit access to Banking'
        USING ERRCODE = '42501';
    END IF;
  END IF;
END;
$function$;
REVOKE ALL ON FUNCTION public.pc_assert_can_write() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.pc_assert_can_write() TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.pc_is_admin()
RETURNS boolean
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
  SELECT coalesce(public.get_user_role_name() IN ('Super Admin', 'Primary Admin', 'Company Admin'), false);
$function$;
REVOKE ALL ON FUNCTION public.pc_is_admin() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.pc_is_admin() TO authenticated, service_role;

-- Transfers get their own document series.
CREATE OR REPLACE FUNCTION public.pc_next_document_number(p_tenant_id uuid, p_doc_type text)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_year     INTEGER := EXTRACT(YEAR FROM CURRENT_DATE)::INTEGER;
  v_next     INTEGER;
BEGIN
  PERFORM public.assert_tenant_access(p_tenant_id);
  IF p_doc_type NOT IN ('PCV','PCR','PCC','PCT') THEN
    RAISE EXCEPTION 'INVALID_DOC_TYPE: %', p_doc_type USING ERRCODE = 'P0001';
  END IF;

  INSERT INTO pc_document_counters (tenant_id, doc_type, year, last_number)
  VALUES (p_tenant_id, p_doc_type, v_year, 1)
  ON CONFLICT (tenant_id, doc_type, year)
  DO UPDATE SET last_number = pc_document_counters.last_number + 1
  RETURNING last_number INTO v_next;

  RETURN p_doc_type || '-' || v_year::TEXT || '-' || LPAD(v_next::TEXT, greatest(4, length(v_next::TEXT)), '0');
END;
$function$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 4. Guard: prepared_by, fund settings, fund relink/delete
-- ─────────────────────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.pc_guard_direct_writes()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public'
AS $function$
DECLARE
  v_status TEXT;
  v_id     UUID;
BEGIN
  -- Only direct PostgREST writes are policed. SECURITY DEFINER RPCs run as their
  -- owner (postgres) and service-role edge functions are trusted.
  IF current_user NOT IN ('authenticated', 'anon') THEN
    RETURN COALESCE(NEW, OLD);
  END IF;

  IF TG_TABLE_NAME = 'petty_cash_vouchers' THEN
    IF TG_OP = 'INSERT' THEN
      IF NEW.status NOT IN ('draft', 'pending')
         OR NEW.journal_entry_id IS NOT NULL OR NEW.approved_at IS NOT NULL
         OR NEW.approved_by IS NOT NULL
         OR NEW.reversed_at IS NOT NULL OR NEW.replenishment_id IS NOT NULL
         OR NEW.reversal_voucher_id IS NOT NULL THEN
        RAISE EXCEPTION 'PC_LOCKED: a voucher is created as a draft and posted with post_pcv'
          USING ERRCODE = 'P0010';
      END IF;
      NEW.voucher_number := pc_assign_pcv_number(
        NEW.tenant_id, EXTRACT(YEAR FROM COALESCE(NEW.date, CURRENT_DATE))::int);
      -- The preparer is whoever creates the voucher; never trust the client's value.
      NEW.prepared_by := pc_current_user_id();
      RETURN NEW;

    ELSIF TG_OP = 'UPDATE' THEN
      IF OLD.status IN ('approved', 'reversed') THEN
        IF (to_jsonb(NEW) - 'receipt_urls') IS DISTINCT FROM (to_jsonb(OLD) - 'receipt_urls') THEN
          RAISE EXCEPTION 'PC_LOCKED: voucher % is posted; reverse it instead of editing it', OLD.voucher_number
            USING ERRCODE = 'P0010';
        END IF;
        RETURN NEW;
      END IF;
      IF NEW.status NOT IN ('draft', 'pending', 'rejected')
         OR NEW.journal_entry_id    IS DISTINCT FROM OLD.journal_entry_id
         OR NEW.approved_at         IS DISTINCT FROM OLD.approved_at
         OR NEW.approved_by         IS DISTINCT FROM OLD.approved_by
         OR NEW.prepared_by         IS DISTINCT FROM OLD.prepared_by
         OR NEW.reversed_at         IS DISTINCT FROM OLD.reversed_at
         OR NEW.replenishment_id    IS DISTINCT FROM OLD.replenishment_id
         OR NEW.reversal_voucher_id IS DISTINCT FROM OLD.reversal_voucher_id
         OR NEW.voucher_number      IS DISTINCT FROM OLD.voucher_number THEN
        RAISE EXCEPTION 'PC_LOCKED: approve a voucher with post_pcv and reverse it with reverse_pcv'
          USING ERRCODE = 'P0010';
      END IF;
      RETURN NEW;

    ELSE -- DELETE
      IF OLD.status IN ('approved', 'reversed') THEN
        RAISE EXCEPTION 'PC_LOCKED: voucher % is posted and cannot be deleted', OLD.voucher_number
          USING ERRCODE = 'P0010';
      END IF;
      RETURN OLD;
    END IF;

  ELSIF TG_TABLE_NAME = 'petty_cash_voucher_lines' THEN
    FOREACH v_id IN ARRAY ARRAY[
      CASE WHEN TG_OP <> 'INSERT' THEN OLD.voucher_id END,
      CASE WHEN TG_OP <> 'DELETE' THEN NEW.voucher_id END
    ] LOOP
      CONTINUE WHEN v_id IS NULL;
      SELECT status INTO v_status FROM petty_cash_vouchers WHERE id = v_id;
      IF v_status IN ('approved', 'reversed') THEN
        RAISE EXCEPTION 'PC_LOCKED: lines of a posted voucher cannot change'
          USING ERRCODE = 'P0010';
      END IF;
    END LOOP;
    RETURN COALESCE(NEW, OLD);

  ELSIF TG_TABLE_NAME = 'petty_cash_replenishments' THEN
    IF TG_OP = 'INSERT' THEN
      IF NEW.status <> 'draft' OR NEW.journal_entry_id IS NOT NULL THEN
        RAISE EXCEPTION 'PC_LOCKED: a replenishment is created as a draft and posted with post_pcr'
          USING ERRCODE = 'P0010';
      END IF;
    ELSIF TG_OP = 'UPDATE' THEN
      IF OLD.status <> 'draft'
         OR NEW.status NOT IN ('draft', 'cancelled')
         OR NEW.journal_entry_id IS DISTINCT FROM OLD.journal_entry_id THEN
        RAISE EXCEPTION 'PC_LOCKED: replenishment % is posted or can only change through post_pcr', OLD.replenishment_number
          USING ERRCODE = 'P0010';
      END IF;
    ELSIF OLD.status <> 'draft' THEN
      RAISE EXCEPTION 'PC_LOCKED: replenishment % is posted and cannot be deleted', OLD.replenishment_number
        USING ERRCODE = 'P0010';
    END IF;
    RETURN COALESCE(NEW, OLD);

  ELSIF TG_TABLE_NAME = 'petty_cash_counts' THEN
    IF TG_OP = 'INSERT' THEN
      IF NEW.status <> 'draft' OR NEW.journal_entry_id IS NOT NULL OR NEW.posted_at IS NOT NULL THEN
        RAISE EXCEPTION 'PC_LOCKED: a cash count is created as a draft and posted with post_pc_count'
          USING ERRCODE = 'P0010';
      END IF;
    ELSIF TG_OP = 'UPDATE' THEN
      IF OLD.status <> 'draft'
         OR NEW.status NOT IN ('draft', 'cancelled')
         OR NEW.journal_entry_id IS DISTINCT FROM OLD.journal_entry_id
         OR NEW.approved_by      IS DISTINCT FROM OLD.approved_by
         OR NEW.posted_at        IS DISTINCT FROM OLD.posted_at THEN
        RAISE EXCEPTION 'PC_LOCKED: cash count % is posted or can only change through post_pc_count', OLD.count_number
          USING ERRCODE = 'P0010';
      END IF;
    ELSIF OLD.status <> 'draft' THEN
      RAISE EXCEPTION 'PC_LOCKED: cash count % is posted and cannot be deleted', OLD.count_number
        USING ERRCODE = 'P0010';
    END IF;
    RETURN COALESCE(NEW, OLD);

  ELSIF TG_TABLE_NAME = 'petty_cash_count_denominations' THEN
    FOREACH v_id IN ARRAY ARRAY[
      CASE WHEN TG_OP <> 'INSERT' THEN OLD.count_id END,
      CASE WHEN TG_OP <> 'DELETE' THEN NEW.count_id END
    ] LOOP
      CONTINUE WHEN v_id IS NULL;
      SELECT status INTO v_status FROM petty_cash_counts WHERE id = v_id;
      IF v_status IS NOT NULL AND v_status <> 'draft' THEN
        RAISE EXCEPTION 'PC_LOCKED: denominations of a posted cash count cannot change'
          USING ERRCODE = 'P0010';
      END IF;
    END LOOP;
    RETURN COALESCE(NEW, OLD);

  ELSIF TG_TABLE_NAME = 'petty_cash_accounts' THEN
    IF TG_OP = 'UPDATE' THEN
      IF NEW.require_separate_approver IS DISTINCT FROM OLD.require_separate_approver
         AND NOT pc_is_admin() THEN
        RAISE EXCEPTION 'PC_ADMIN_ONLY: only an admin can change who may approve this fund''s vouchers'
          USING ERRCODE = '42501';
      END IF;
      IF NEW.account_id IS DISTINCT FROM OLD.account_id AND EXISTS (
           SELECT 1 FROM journal_lines jl JOIN journal_entries je ON je.id = jl.journal_entry_id
           WHERE jl.account_id = OLD.account_id AND je.status = 'posted') THEN
        RAISE EXCEPTION 'PC_LOCKED: fund % has posted history; its GL account cannot be relinked', OLD.account_name
          USING ERRCODE = 'P0010';
      END IF;
    ELSIF TG_OP = 'DELETE' THEN
      IF EXISTS (SELECT 1 FROM petty_cash_vouchers WHERE petty_cash_account_id = OLD.id)
         OR EXISTS (SELECT 1 FROM petty_cash_replenishments WHERE petty_cash_account_id = OLD.id)
         OR EXISTS (SELECT 1 FROM petty_cash_counts WHERE petty_cash_account_id = OLD.id) THEN
        RAISE EXCEPTION 'PC_LOCKED: fund % has history; deactivate it instead of deleting it', OLD.account_name
          USING ERRCODE = 'P0010';
      END IF;
    END IF;
    RETURN COALESCE(NEW, OLD);
  END IF;

  RETURN COALESCE(NEW, OLD);
END;
$function$;

DROP TRIGGER IF EXISTS trg_pc_guard ON public.petty_cash_accounts;
CREATE TRIGGER trg_pc_guard BEFORE INSERT OR UPDATE OR DELETE ON public.petty_cash_accounts
  FOR EACH ROW EXECUTE FUNCTION public.pc_guard_direct_writes();

-- approved_by for every path that approves (post_pcv sets it too; this covers the import).
CREATE OR REPLACE FUNCTION public.pc_stamp_approver()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
BEGIN
  IF NEW.status = 'approved' AND NEW.approved_by IS NULL
     AND (TG_OP = 'INSERT' OR OLD.status IS DISTINCT FROM 'approved') THEN
    NEW.approved_by := pc_current_user_id();
  END IF;
  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS trg_pc_stamp_approver ON public.petty_cash_vouchers;
CREATE TRIGGER trg_pc_stamp_approver BEFORE INSERT OR UPDATE ON public.petty_cash_vouchers
  FOR EACH ROW EXECUTE FUNCTION public.pc_stamp_approver();

-- ─────────────────────────────────────────────────────────────────────────────
-- 5. RLS: writes need edit access to Banking
-- ─────────────────────────────────────────────────────────────────────────────

DROP POLICY IF EXISTS "Authorized users can manage pc accounts"       ON public.petty_cash_accounts;
DROP POLICY IF EXISTS "Authorized users can manage pc vouchers"       ON public.petty_cash_vouchers;
DROP POLICY IF EXISTS "Authorized users can manage pc replenishments" ON public.petty_cash_replenishments;
DROP POLICY IF EXISTS "Authorized users can manage pc voucher lines"  ON public.petty_cash_voucher_lines;
DROP POLICY IF EXISTS tenant_manage_pc_import_batches  ON public.petty_cash_import_batches;
DROP POLICY IF EXISTS tenant_manage_pc_import_lines    ON public.petty_cash_import_lines;
DROP POLICY IF EXISTS tenant_manage_pc_import_discards ON public.petty_cash_import_discards;
DROP POLICY IF EXISTS tenant_manage_pc_account_map     ON public.petty_cash_account_map;
DROP POLICY IF EXISTS pc_counts_insert ON public.petty_cash_counts;
DROP POLICY IF EXISTS pc_counts_update ON public.petty_cash_counts;
DROP POLICY IF EXISTS pc_counts_delete ON public.petty_cash_counts;
DROP POLICY IF EXISTS pc_count_denoms_all ON public.petty_cash_count_denominations;

DO $pol$
DECLARE
  t    text;
  pred text := 'tenant_id = (SELECT public.get_user_tenant_id()) AND (SELECT public.can_write_banking())';
BEGIN
  FOREACH t IN ARRAY ARRAY['petty_cash_accounts', 'petty_cash_vouchers', 'petty_cash_replenishments',
                           'petty_cash_import_batches', 'petty_cash_import_lines',
                           'petty_cash_import_discards', 'petty_cash_account_map'] LOOP
    EXECUTE format('CREATE POLICY pc_write_insert ON public.%I FOR INSERT TO authenticated WITH CHECK (%s)', t, pred);
    EXECUTE format('CREATE POLICY pc_write_update ON public.%I FOR UPDATE TO authenticated USING (%s) WITH CHECK (%s)', t, pred, pred);
    EXECUTE format('CREATE POLICY pc_write_delete ON public.%I FOR DELETE TO authenticated USING (%s)', t, pred);
  END LOOP;
END
$pol$;

CREATE POLICY pc_write_insert ON public.petty_cash_counts FOR INSERT TO authenticated
  WITH CHECK (tenant_id = (SELECT public.get_user_tenant_id()) AND (SELECT public.can_write_banking()));
CREATE POLICY pc_write_update ON public.petty_cash_counts FOR UPDATE TO authenticated
  USING (tenant_id = (SELECT public.get_user_tenant_id()) AND (SELECT public.can_write_banking()))
  WITH CHECK (tenant_id = (SELECT public.get_user_tenant_id()) AND (SELECT public.can_write_banking()));
CREATE POLICY pc_write_delete ON public.petty_cash_counts FOR DELETE TO authenticated
  USING (tenant_id = (SELECT public.get_user_tenant_id()) AND (SELECT public.can_write_banking())
         AND status = 'draft');

DO $pol2$
DECLARE
  r    record;
  pred text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('petty_cash_voucher_lines', 'voucher_id', 'petty_cash_vouchers'),
      ('petty_cash_count_denominations', 'count_id', 'petty_cash_counts')) AS x(t, fk, parent) LOOP
    pred := format('(SELECT public.can_write_banking()) AND %I IN (SELECT p.id FROM public.%I p WHERE p.tenant_id = (SELECT public.get_user_tenant_id()))',
                   r.fk, r.parent);
    EXECUTE format('CREATE POLICY pc_write_insert ON public.%I FOR INSERT TO authenticated WITH CHECK (%s)', r.t, pred);
    EXECUTE format('CREATE POLICY pc_write_update ON public.%I FOR UPDATE TO authenticated USING (%s) WITH CHECK (%s)', r.t, pred, pred);
    EXECUTE format('CREATE POLICY pc_write_delete ON public.%I FOR DELETE TO authenticated USING (%s)', r.t, pred);
  END LOOP;
END
$pol2$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 6. post_pcv: permission, segregation of duties, approved_by, audit
-- ─────────────────────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.post_pcv(p_voucher_id uuid)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_tenant_id      UUID := get_user_tenant_id();
  v_user_id        UUID;
  v_fund_id        UUID;
  v_voucher        petty_cash_vouchers%ROWTYPE;
  v_coa_account_id UUID;
  v_sod            BOOLEAN;
  v_balance        NUMERIC(14,2);
  v_je_id          UUID;
  v_line_total     NUMERIC(14,2);
  v_period_closed  BOOLEAN;
BEGIN
  PERFORM public.pc_assert_can_write();
  SELECT id INTO v_user_id FROM users WHERE auth_user_id = auth.uid() LIMIT 1;

  SELECT petty_cash_account_id INTO v_fund_id
  FROM petty_cash_vouchers
  WHERE id = p_voucher_id AND tenant_id = v_tenant_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'VOUCHER_NOT_FOUND: %', p_voucher_id USING ERRCODE = 'P0001';
  END IF;

  -- Lock the fund first (same order as post_imprest_replenishment), then the voucher.
  v_balance := pc_locked_ledger_balance(v_fund_id, v_tenant_id);

  SELECT * INTO v_voucher
  FROM petty_cash_vouchers
  WHERE id = p_voucher_id AND tenant_id = v_tenant_id
  FOR UPDATE;

  IF v_voucher.petty_cash_account_id IS DISTINCT FROM v_fund_id THEN
    RAISE EXCEPTION 'CONCURRENT_CHANGE: voucher % changed fund while posting, retry', v_voucher.voucher_number
      USING ERRCODE = 'P0007';
  END IF;

  IF v_voucher.status NOT IN ('draft', 'pending') THEN
    RAISE EXCEPTION 'INVALID_STATE: voucher is "%", only draft or pending vouchers can be posted', v_voucher.status
      USING ERRCODE = 'P0002';
  END IF;

  SELECT account_id, require_separate_approver INTO v_coa_account_id, v_sod
  FROM petty_cash_accounts
  WHERE id = v_voucher.petty_cash_account_id;

  IF v_sod AND v_voucher.prepared_by IS NOT DISTINCT FROM v_user_id THEN
    RAISE EXCEPTION 'SAME_APPROVER: this fund needs a different person to approve the vouchers you prepare'
      USING ERRCODE = 'P0012';
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM fiscal_periods
    WHERE tenant_id = v_tenant_id
      AND v_voucher.date BETWEEN period_start AND period_end
      AND status = 'closed'
  ) INTO v_period_closed;
  IF v_period_closed THEN
    RAISE EXCEPTION 'PERIOD_LOCKED: voucher date % is in a closed period', v_voucher.date
      USING ERRCODE = 'P0003';
  END IF;

  SELECT COALESCE(SUM(amount), 0) INTO v_line_total
  FROM petty_cash_voucher_lines
  WHERE voucher_id = p_voucher_id;

  IF v_line_total <= 0 THEN
    RAISE EXCEPTION 'EMPTY_VOUCHER: voucher has no positive line amounts' USING ERRCODE = 'P0004';
  END IF;

  IF ROUND(v_line_total, 2) <> ROUND(v_voucher.total_amount, 2) THEN
    RAISE EXCEPTION 'TOTAL_MISMATCH: line sum % <> header total %', v_line_total, v_voucher.total_amount
      USING ERRCODE = 'P0005';
  END IF;

  IF v_balance < v_line_total THEN
    RAISE EXCEPTION 'INSUFFICIENT_FUNDS: available %, required %', v_balance, v_line_total
      USING ERRCODE = 'P0006';
  END IF;

  INSERT INTO journal_entries (
    tenant_id, description, entry_date, status, is_system_generated,
    entry_type, reference, cash_flow_category, posted_at, created_by,
    source_type, source_id
  )
  VALUES (
    v_tenant_id,
    'Petty Cash Voucher ' || v_voucher.voucher_number,
    v_voucher.date, 'posted', true,
    'petty_cash', v_voucher.voucher_number, 'operating', now(), v_user_id,
    'petty_cash_voucher', p_voucher_id
  )
  RETURNING id INTO v_je_id;

  INSERT INTO journal_lines (journal_entry_id, account_id, debit, credit)
  SELECT v_je_id, account_id, amount, 0
  FROM petty_cash_voucher_lines
  WHERE voucher_id = p_voucher_id;

  INSERT INTO journal_lines (journal_entry_id, account_id, debit, credit)
  VALUES (v_je_id, v_coa_account_id, 0, v_line_total);

  UPDATE petty_cash_vouchers
  SET status = 'approved',
      approved_at = now(),
      approved_by = v_user_id,
      journal_entry_id = v_je_id
  WHERE id = p_voucher_id;

  INSERT INTO audit_logs (tenant_id, user_id, action, table_name, record_id, details)
  VALUES (v_tenant_id, v_user_id, 'Petty Cash Voucher Approved', 'petty_cash_vouchers', p_voucher_id,
          jsonb_build_object('voucher_number', v_voucher.voucher_number, 'journal_entry_id', v_je_id,
                             'amount', v_line_total, 'prepared_by', v_voucher.prepared_by));

  RETURN v_je_id;
END;
$function$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 7. Permission gate in the other writing RPCs
-- ─────────────────────────────────────────────────────────────────────────────
-- Injected as the first statement of each body, so their logic stays exactly as
-- deployed. Aborts if a body has no top-level "BEGIN" line to anchor on.

DO $inj$
DECLARE
  f text;
  d text;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'post_pcr(uuid)',
    'post_pc_count(uuid)',
    'reverse_pcv(uuid,date,text)',
    'post_imprest_replenishment(uuid,uuid,date,uuid[],boolean)',
    'post_petty_cash_import_batch(uuid)',
    'revert_petty_cash_import_batch(uuid,text)',
    'discard_petty_cash_import_batch(uuid,text)',
    'rectify_petty_cash_import_line(uuid,date,uuid)',
    'reclassify_petty_cash_suspense_lines(uuid[],uuid,boolean)',
    'create_petty_cash_expense_account(text,text)'
  ] LOOP
    d := pg_get_functiondef(('public.' || f)::regprocedure);
    CONTINUE WHEN d LIKE '%pc_assert_can_write%';
    IF position(E'\nBEGIN\n' IN d) = 0 THEN
      RAISE EXCEPTION 'pc controls: no top-level BEGIN in %', f;
    END IF;
    d := regexp_replace(d, E'\nBEGIN\n',
                        E'\nBEGIN\n  PERFORM public.pc_assert_can_write();  -- petty_cash_controls 2026-12-23\n');
    EXECUTE d;
  END LOOP;
END
$inj$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 8. reverse_pcr: undo a posted top-up / imprest replenishment
-- ─────────────────────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.reverse_pcr(p_replenishment_id uuid, p_date date DEFAULT NULL, p_reason text DEFAULT NULL)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_tenant_id UUID := get_user_tenant_id();
  v_user_id   UUID;
  v_fund_id   UUID;
  v_fund_gl   UUID;
  v_balance   NUMERIC(14,2);
  v_rep       petty_cash_replenishments%ROWTYPE;
  v_orig      journal_entries%ROWTYPE;
  v_date      DATE := COALESCE(p_date, CURRENT_DATE);
  v_fund_move NUMERIC(14,2);
  v_rev_id    UUID;
  v_unstamped INTEGER;
BEGIN
  PERFORM public.pc_assert_can_write();
  SELECT id INTO v_user_id FROM users WHERE auth_user_id = auth.uid() LIMIT 1;

  SELECT petty_cash_account_id INTO v_fund_id
  FROM petty_cash_replenishments
  WHERE id = p_replenishment_id AND tenant_id = v_tenant_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'REPLENISHMENT_NOT_FOUND: %', p_replenishment_id USING ERRCODE = 'P0001';
  END IF;

  v_balance := pc_locked_ledger_balance(v_fund_id, v_tenant_id);
  SELECT account_id INTO v_fund_gl FROM petty_cash_accounts WHERE id = v_fund_id;

  SELECT * INTO v_rep FROM petty_cash_replenishments
  WHERE id = p_replenishment_id AND tenant_id = v_tenant_id
  FOR UPDATE;

  IF v_rep.status <> 'approved' OR v_rep.journal_entry_id IS NULL THEN
    RAISE EXCEPTION 'INVALID_STATE: replenishment is "%", only a posted replenishment can be reversed', v_rep.status
      USING ERRCODE = 'P0002';
  END IF;

  SELECT * INTO v_orig FROM journal_entries
  WHERE id = v_rep.journal_entry_id AND tenant_id = v_tenant_id
  FOR UPDATE;
  IF NOT FOUND OR v_orig.status <> 'posted' OR v_orig.voided_at IS NOT NULL OR v_orig.reversed_by IS NOT NULL THEN
    RAISE EXCEPTION 'ALREADY_REVERSED: the entry behind replenishment % is already reversed or voided', v_rep.replenishment_number
      USING ERRCODE = 'P0009';
  END IF;

  IF v_date < v_orig.entry_date THEN
    RAISE EXCEPTION 'INVALID_DATE: reversal date % is before the replenishment''s posting date %', v_date, v_orig.entry_date
      USING ERRCODE = 'P0011';
  END IF;
  IF EXISTS (SELECT 1 FROM fiscal_periods WHERE tenant_id = v_tenant_id
             AND v_date BETWEEN period_start AND period_end AND status = 'closed') THEN
    RAISE EXCEPTION 'PERIOD_LOCKED: reversal date % is in a closed period', v_date USING ERRCODE = 'P0003';
  END IF;

  -- The reversal takes back what the top-up put into the fund. The box cannot hold less than nothing.
  SELECT -coalesce(sum(debit - credit), 0) INTO v_fund_move
  FROM journal_lines WHERE journal_entry_id = v_orig.id AND account_id = v_fund_gl;
  IF v_balance + v_fund_move < 0 THEN
    RAISE EXCEPTION 'INSUFFICIENT_FUNDS: available %, required %', v_balance, -v_fund_move
      USING ERRCODE = 'P0006';
  END IF;

  INSERT INTO journal_entries (
    tenant_id, description, entry_date, status, is_system_generated,
    entry_type, reference, cash_flow_category, posted_at, created_by,
    source_type, source_id, reversal_of
  ) VALUES (
    v_tenant_id, 'Reversal: Petty Cash Replenishment ' || v_rep.replenishment_number,
    v_date, 'posted', true,
    'petty_cash_replenishment_reversal', 'REV-' || v_rep.replenishment_number,
    v_orig.cash_flow_category, now(), v_user_id,
    'petty_cash_replenishment_reversal', v_orig.id, v_orig.id
  ) RETURNING id INTO v_rev_id;

  INSERT INTO journal_lines (journal_entry_id, tenant_id, account_id, debit, credit,
                             cost_center_id, customer_id, vendor_id, item_id, asset_id, memo)
  SELECT v_rev_id, v_tenant_id, jl.account_id, jl.credit, jl.debit,
         jl.cost_center_id, jl.customer_id, jl.vendor_id, jl.item_id, jl.asset_id, jl.memo
  FROM journal_lines jl WHERE jl.journal_entry_id = v_orig.id ORDER BY jl.seq;

  UPDATE journal_entries SET reversed_by = v_rev_id WHERE id = v_orig.id;

  -- Vouchers this replenishment reimbursed are unreimbursed again.
  UPDATE petty_cash_vouchers SET replenishment_id = NULL WHERE replenishment_id = p_replenishment_id;
  GET DIAGNOSTICS v_unstamped = ROW_COUNT;

  UPDATE petty_cash_replenishments SET status = 'reversed' WHERE id = p_replenishment_id;

  INSERT INTO audit_logs (tenant_id, user_id, action, table_name, record_id, details)
  VALUES (v_tenant_id, v_user_id, 'Petty Cash Replenishment Reversed', 'petty_cash_replenishments', p_replenishment_id,
          jsonb_build_object('replenishment_number', v_rep.replenishment_number, 'journal_entry_id', v_orig.id,
                             'reversal_entry_id', v_rev_id, 'reversal_date', v_date, 'amount', v_rep.amount,
                             'vouchers_unreimbursed', v_unstamped, 'reason', p_reason));
  RETURN v_rev_id;
END;
$function$;
REVOKE ALL ON FUNCTION public.reverse_pcr(uuid, date, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reverse_pcr(uuid, date, text) TO authenticated, service_role;

-- ─────────────────────────────────────────────────────────────────────────────
-- 9. reverse_pc_count: undo a posted cash count (and its variance entry)
-- ─────────────────────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.reverse_pc_count(p_count_id uuid, p_date date DEFAULT NULL, p_reason text DEFAULT NULL)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_tenant_id UUID := get_user_tenant_id();
  v_user_id   UUID;
  v_fund_id   UUID;
  v_fund_gl   UUID;
  v_balance   NUMERIC(14,2);
  v_count     petty_cash_counts%ROWTYPE;
  v_orig      journal_entries%ROWTYPE;
  v_date      DATE := COALESCE(p_date, CURRENT_DATE);
  v_fund_move NUMERIC(14,2);
  v_rev_id    UUID;
BEGIN
  PERFORM public.pc_assert_can_write();
  SELECT id INTO v_user_id FROM users WHERE auth_user_id = auth.uid() LIMIT 1;

  SELECT petty_cash_account_id INTO v_fund_id
  FROM petty_cash_counts WHERE id = p_count_id AND tenant_id = v_tenant_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'COUNT_NOT_FOUND: %', p_count_id USING ERRCODE = 'P0001';
  END IF;

  v_balance := pc_locked_ledger_balance(v_fund_id, v_tenant_id);
  SELECT account_id INTO v_fund_gl FROM petty_cash_accounts WHERE id = v_fund_id;

  SELECT * INTO v_count FROM petty_cash_counts
  WHERE id = p_count_id AND tenant_id = v_tenant_id
  FOR UPDATE;
  IF v_count.status <> 'posted' THEN
    RAISE EXCEPTION 'INVALID_STATE: count is "%", only a posted count can be reversed', v_count.status
      USING ERRCODE = 'P0002';
  END IF;

  IF v_date < v_count.count_date THEN
    RAISE EXCEPTION 'INVALID_DATE: reversal date % is before the count date %', v_date, v_count.count_date
      USING ERRCODE = 'P0011';
  END IF;
  IF EXISTS (SELECT 1 FROM fiscal_periods WHERE tenant_id = v_tenant_id
             AND v_date BETWEEN period_start AND period_end AND status = 'closed') THEN
    RAISE EXCEPTION 'PERIOD_LOCKED: reversal date % is in a closed period', v_date USING ERRCODE = 'P0003';
  END IF;

  -- A balanced count posted no entry; reversing it only reopens the record history.
  IF v_count.journal_entry_id IS NOT NULL THEN
    SELECT * INTO v_orig FROM journal_entries
    WHERE id = v_count.journal_entry_id AND tenant_id = v_tenant_id
    FOR UPDATE;
    IF NOT FOUND OR v_orig.status <> 'posted' OR v_orig.voided_at IS NOT NULL OR v_orig.reversed_by IS NOT NULL THEN
      RAISE EXCEPTION 'ALREADY_REVERSED: the variance entry of count % is already reversed or voided', v_count.count_number
        USING ERRCODE = 'P0009';
    END IF;

    SELECT -coalesce(sum(debit - credit), 0) INTO v_fund_move
    FROM journal_lines WHERE journal_entry_id = v_orig.id AND account_id = v_fund_gl;
    IF v_balance + v_fund_move < 0 THEN
      RAISE EXCEPTION 'INSUFFICIENT_FUNDS: available %, required %', v_balance, -v_fund_move
        USING ERRCODE = 'P0006';
    END IF;

    INSERT INTO journal_entries (
      tenant_id, description, entry_date, status, is_system_generated,
      entry_type, reference, cash_flow_category, posted_at, created_by,
      source_type, source_id, reversal_of
    ) VALUES (
      v_tenant_id, 'Reversal: Petty Cash Count Variance ' || v_count.count_number,
      v_date, 'posted', true,
      'petty_cash_count_reversal', 'REV-' || v_count.count_number,
      v_orig.cash_flow_category, now(), v_user_id,
      'petty_cash_count_reversal', v_orig.id, v_orig.id
    ) RETURNING id INTO v_rev_id;

    INSERT INTO journal_lines (journal_entry_id, tenant_id, account_id, debit, credit,
                               cost_center_id, customer_id, vendor_id, item_id, asset_id, memo)
    SELECT v_rev_id, v_tenant_id, jl.account_id, jl.credit, jl.debit,
           jl.cost_center_id, jl.customer_id, jl.vendor_id, jl.item_id, jl.asset_id, jl.memo
    FROM journal_lines jl WHERE jl.journal_entry_id = v_orig.id ORDER BY jl.seq;

    UPDATE journal_entries SET reversed_by = v_rev_id WHERE id = v_orig.id;
  END IF;

  UPDATE petty_cash_counts SET status = 'reversed' WHERE id = p_count_id;

  INSERT INTO audit_logs (tenant_id, user_id, action, table_name, record_id, details)
  VALUES (v_tenant_id, v_user_id, 'Petty Cash Count Reversed', 'petty_cash_counts', p_count_id,
          jsonb_build_object('count_number', v_count.count_number, 'journal_entry_id', v_count.journal_entry_id,
                             'reversal_entry_id', v_rev_id, 'reversal_date', v_date,
                             'variance', v_count.variance, 'reason', p_reason));
  RETURN v_rev_id;   -- NULL when the count had no variance entry
END;
$function$;
REVOKE ALL ON FUNCTION public.reverse_pc_count(uuid, date, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reverse_pc_count(uuid, date, text) TO authenticated, service_role;

-- ─────────────────────────────────────────────────────────────────────────────
-- 10. post_pc_transfer: fund to fund, one transaction
-- ─────────────────────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.post_pc_transfer(p_from uuid, p_to uuid, p_amount numeric, p_date date, p_memo text DEFAULT NULL)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_tenant_id UUID := get_user_tenant_id();
  v_user_id   UUID;
  v_from      petty_cash_accounts%ROWTYPE;
  v_to        petty_cash_accounts%ROWTYPE;
  v_bal_from  NUMERIC(14,2);
  v_number    TEXT;
  v_je_id     UUID;
BEGIN
  PERFORM public.pc_assert_can_write();
  SELECT id INTO v_user_id FROM users WHERE auth_user_id = auth.uid() LIMIT 1;

  IF p_from = p_to THEN
    RAISE EXCEPTION 'SAME_FUND: source and target funds must differ' USING ERRCODE = 'P0001';
  END IF;
  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: transfer amount must be positive' USING ERRCODE = 'P0003';
  END IF;

  SELECT * INTO v_from FROM petty_cash_accounts WHERE id = p_from AND tenant_id = v_tenant_id;
  SELECT * INTO v_to   FROM petty_cash_accounts WHERE id = p_to   AND tenant_id = v_tenant_id;
  IF v_from.id IS NULL OR v_to.id IS NULL THEN
    RAISE EXCEPTION 'PC_ACCOUNT_NOT_FOUND: one of the funds does not exist for this tenant' USING ERRCODE = 'P0001';
  END IF;
  IF NOT v_to.is_active THEN
    RAISE EXCEPTION 'FUND_INACTIVE: % is inactive', v_to.account_name USING ERRCODE = 'P0001';
  END IF;

  IF EXISTS (SELECT 1 FROM fiscal_periods WHERE tenant_id = v_tenant_id
             AND p_date BETWEEN period_start AND period_end AND status = 'closed') THEN
    RAISE EXCEPTION 'PERIOD_LOCKED: date % is in a closed period', p_date USING ERRCODE = 'P0003';
  END IF;

  -- Lock both funds in a fixed (id) order so two opposite transfers cannot deadlock.
  IF p_from < p_to THEN
    v_bal_from := pc_locked_ledger_balance(p_from, v_tenant_id);
    PERFORM pc_locked_ledger_balance(p_to, v_tenant_id);
  ELSE
    PERFORM pc_locked_ledger_balance(p_to, v_tenant_id);
    v_bal_from := pc_locked_ledger_balance(p_from, v_tenant_id);
  END IF;

  IF v_bal_from < p_amount THEN
    RAISE EXCEPTION 'INSUFFICIENT_FUNDS: available %, required %', v_bal_from, p_amount USING ERRCODE = 'P0006';
  END IF;

  v_number := pc_next_document_number(v_tenant_id, 'PCT');

  INSERT INTO journal_entries (
    tenant_id, description, entry_date, status, is_system_generated,
    entry_type, reference, cash_flow_category, posted_at, created_by
  ) VALUES (
    v_tenant_id,
    coalesce(nullif(btrim(p_memo), ''), 'Petty Cash Transfer: ' || v_from.account_name || ' → ' || v_to.account_name),
    p_date, 'posted', true,
    'petty_cash_transfer', v_number, 'internal_transfer', now(), v_user_id
  ) RETURNING id INTO v_je_id;

  INSERT INTO journal_lines (journal_entry_id, account_id, debit, credit) VALUES
    (v_je_id, v_to.account_id,   p_amount, 0),
    (v_je_id, v_from.account_id, 0, p_amount);

  RETURN v_je_id;
END;
$function$;
REVOKE ALL ON FUNCTION public.post_pc_transfer(uuid, uuid, numeric, date, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_pc_transfer(uuid, uuid, numeric, date, text) TO authenticated, service_role;

-- ─────────────────────────────────────────────────────────────────────────────
-- 11. post_pc_opening_float: Dr fund / Cr Opening Balance Equity
-- ─────────────────────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.post_pc_opening_float(p_pc_account_id uuid, p_amount numeric, p_date date, p_reason text DEFAULT NULL)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_tenant_id UUID := get_user_tenant_id();
  v_user_id   UUID;
  v_fund      petty_cash_accounts%ROWTYPE;
  v_obe       UUID;
  v_je_id     UUID;
BEGIN
  PERFORM public.pc_assert_can_write();
  IF NOT pc_is_admin() THEN
    RAISE EXCEPTION 'PC_ADMIN_ONLY: only an admin can post an opening balance' USING ERRCODE = '42501';
  END IF;
  SELECT id INTO v_user_id FROM users WHERE auth_user_id = auth.uid() LIMIT 1;

  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: opening float must be positive' USING ERRCODE = 'P0003';
  END IF;
  IF p_date IS NULL THEN
    RAISE EXCEPTION 'INVALID_DATE: an opening date is required' USING ERRCODE = 'P0011';
  END IF;

  SELECT * INTO v_fund FROM petty_cash_accounts WHERE id = p_pc_account_id AND tenant_id = v_tenant_id;
  IF v_fund.id IS NULL THEN
    RAISE EXCEPTION 'PC_ACCOUNT_NOT_FOUND: %', p_pc_account_id USING ERRCODE = 'P0001';
  END IF;

  PERFORM pc_locked_ledger_balance(p_pc_account_id, v_tenant_id);

  IF EXISTS (SELECT 1 FROM journal_entries
             WHERE source_type = 'petty_cash_opening' AND source_id = p_pc_account_id
               AND status = 'posted' AND reversed_by IS NULL) THEN
    RAISE EXCEPTION 'OPENING_EXISTS: % already has an opening float; reverse it first to change it', v_fund.account_name
      USING ERRCODE = 'P0013';
  END IF;

  IF EXISTS (SELECT 1 FROM fiscal_periods WHERE tenant_id = v_tenant_id
             AND p_date BETWEEN period_start AND period_end AND status = 'closed') THEN
    RAISE EXCEPTION 'PERIOD_LOCKED: date % is in a closed period', p_date USING ERRCODE = 'P0003';
  END IF;

  SELECT a.id INTO v_obe FROM accounts a
  WHERE a.tenant_id = v_tenant_id AND account_is_obe(a.id)
  ORDER BY (btrim(a.account_code) = '3900') DESC, a.created_at
  LIMIT 1;
  IF v_obe IS NULL THEN
    RAISE EXCEPTION 'OBE_NOT_FOUND: no Opening Balance Equity account (3900) for this tenant' USING ERRCODE = 'P0001';
  END IF;

  INSERT INTO journal_entries (
    tenant_id, description, entry_date, status, is_system_generated,
    entry_type, reference, posted_at, created_by, source_type, source_id
  ) VALUES (
    v_tenant_id, 'Petty cash opening float — ' || v_fund.account_name,
    p_date, 'posted', true,
    'opening_balance', 'PC-OPEN', now(), v_user_id,
    'petty_cash_opening', p_pc_account_id
  ) RETURNING id INTO v_je_id;

  INSERT INTO journal_lines (journal_entry_id, account_id, debit, credit) VALUES
    (v_je_id, v_fund.account_id, p_amount, 0),
    (v_je_id, v_obe, 0, p_amount);

  INSERT INTO audit_logs (tenant_id, user_id, action, table_name, record_id, details)
  VALUES (v_tenant_id, v_user_id, 'Petty Cash Opening Float Posted', 'petty_cash_accounts', p_pc_account_id,
          jsonb_build_object('fund', v_fund.account_name, 'journal_entry_id', v_je_id,
                             'amount', p_amount, 'date', p_date, 'reason', p_reason));
  RETURN v_je_id;
END;
$function$;
REVOKE ALL ON FUNCTION public.post_pc_opening_float(uuid, numeric, date, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_pc_opening_float(uuid, numeric, date, text) TO authenticated, service_role;
