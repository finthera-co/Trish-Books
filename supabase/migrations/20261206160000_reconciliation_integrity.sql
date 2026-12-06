-- ═══════════════════════════════════════════════════════════════════════════
-- Bank reconciliation: integrity.
--
-- Closes the gaps left after 20261206140000_reconciliation_blocking_fixes:
--   1. complete / undo / discard / add-adjustment are single SECURITY DEFINER
--      functions (one transaction each); the browser no longer writes
--      bank_reconciliations or reconciliation_adjustments directly.
--   2. completion is decided on the server (balanced, period open, no
--      unresolved feed rows) and always sets locked_at.
--   3. undo is allowed only on the latest reconciliation of an account, clears
--      the lock, un-clears lines and resets feed rows.
--   4. journal entries/lines cleared in a completed reconciliation cannot be
--      voided, edited or deleted.
--   5. one in-progress reconciliation per account; statement dates must move
--      forward; beginning balance comes from the previous reconciliation.
--   6. write policies are role-checked (can_write_banking) and use the wrapped
--      helper form; child rows are frozen once the parent is not in progress.
-- ═══════════════════════════════════════════════════════════════════════════

-- ── Banking-writer helpers (mirror usePermissions.canEdit("banking")) ───────
CREATE OR REPLACE FUNCTION public.can_write_banking()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT coalesce((
    SELECT CASE
      WHEN r.role_name IN ('Super Admin', 'Primary Admin', 'Company Admin') THEN true
      WHEN r.role_name IN ('Reports Only', 'Time Tracking', 'Employee') THEN false
      ELSE coalesce((
        SELECT up.permission_level IN ('full_access', 'create_edit')
        FROM public.user_permissions up
        WHERE up.user_id = u.id AND up.module_name = 'banking'
        LIMIT 1), false)
    END
    FROM public.users u
    JOIN public.roles r ON r.id = u.role_id
    WHERE u.auth_user_id = auth.uid()
    LIMIT 1), false);
$$;
REVOKE ALL ON FUNCTION public.can_write_banking() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_write_banking() TO authenticated, service_role;

-- Raises unless the caller may write banking. Machine callers (service_role /
-- postgres) pass, matching assert_tenant_access.
CREATE OR REPLACE FUNCTION public.assert_banking_writer()
RETURNS void
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF coalesce(auth.role(), '') NOT IN ('anon', 'authenticated')
     AND coalesce(current_setting('role', true), 'none') NOT IN ('anon', 'authenticated') THEN
    RETURN;
  END IF;
  IF NOT public.can_write_banking() THEN
    RAISE EXCEPTION 'RECON_FORBIDDEN: You do not have permission to change bank reconciliations'
      USING ERRCODE = '42501';
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION public.assert_banking_writer() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.assert_banking_writer() TO authenticated, service_role;

-- Signed cleared sum of a reconciliation (the one cleared formula's Σ part).
CREATE OR REPLACE FUNCTION public.reconciliation_cleared_sum(p_reconciliation_id uuid)
RETURNS numeric
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT coalesce(sum(jl.debit - jl.credit), 0)
  FROM public.reconciliation_transactions rt
  JOIN public.journal_lines jl ON jl.id = rt.journal_line_id
  WHERE rt.reconciliation_id = p_reconciliation_id
    AND rt.cleared;
$$;
REVOKE ALL ON FUNCTION public.reconciliation_cleared_sum(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reconciliation_cleared_sum(uuid) TO service_role;

-- ── Reconciliation statuses (discarded = soft-discarded in-progress) ───────
ALTER TABLE public.bank_reconciliations DROP CONSTRAINT IF EXISTS bank_reconciliations_status_check;
ALTER TABLE public.bank_reconciliations
  ADD CONSTRAINT bank_reconciliations_status_check
  CHECK (status IN ('in_progress', 'reconciled', 'discarded'));

-- ── Gap 5: one in-progress per account (backstop for the RPC check) ─────────
CREATE UNIQUE INDEX IF NOT EXISTS bank_reconciliations_one_in_progress
  ON public.bank_reconciliations (bank_account_id)
  WHERE status = 'in_progress';

-- ── start_bank_reconciliation: + role check, overlap/backdate guards, forced
--    beginning balance ──────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.start_bank_reconciliation(
  p_bank_account_id          uuid,
  p_statement_ending_date    date,
  p_statement_ending_balance numeric,
  p_beginning_balance        numeric,
  p_service_charges          numeric DEFAULT 0,
  p_interest_earned          numeric DEFAULT 0,
  p_notes                    text    DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_tenant    uuid;
  v_user      uuid;
  v_recon     uuid;
  v_count     integer;
  v_last_date date;
  v_last_bal  numeric;
  v_begin     numeric;
BEGIN
  IF p_bank_account_id IS NULL OR p_statement_ending_date IS NULL
     OR p_statement_ending_balance IS NULL OR p_beginning_balance IS NULL THEN
    RAISE EXCEPTION 'RECON_BAD_INPUT: bank account, statement date, ending and beginning balance are required'
      USING ERRCODE = '22023';
  END IF;

  SELECT a.tenant_id INTO v_tenant FROM public.accounts a WHERE a.id = p_bank_account_id;
  IF v_tenant IS NULL THEN
    RAISE EXCEPTION 'RECON_ACCOUNT_NOT_FOUND: bank account not found' USING ERRCODE = 'P0002';
  END IF;

  PERFORM public.assert_tenant_access(v_tenant);
  PERFORM public.assert_banking_writer();

  -- Serialise starts per account.
  PERFORM pg_advisory_xact_lock(hashtextextended('bank_recon:' || p_bank_account_id::text, 0));

  IF EXISTS (SELECT 1 FROM public.bank_reconciliations br
             WHERE br.bank_account_id = p_bank_account_id AND br.status = 'in_progress') THEN
    RAISE EXCEPTION 'RECON_IN_PROGRESS_EXISTS: This account already has a reconciliation in progress. Finish or discard it first.'
      USING ERRCODE = 'P0001';
  END IF;

  SELECT br.statement_ending_date, br.statement_ending_balance
    INTO v_last_date, v_last_bal
  FROM public.bank_reconciliations br
  WHERE br.bank_account_id = p_bank_account_id AND br.status = 'reconciled'
  ORDER BY br.statement_ending_date DESC, br.reconciled_at DESC NULLS LAST
  LIMIT 1;

  IF v_last_date IS NOT NULL AND p_statement_ending_date <= v_last_date THEN
    RAISE EXCEPTION 'RECON_DATE_NOT_AFTER_LAST: Statement date must be after the last reconciled statement (%)',
      to_char(v_last_date, 'DD/MM/YYYY') USING ERRCODE = 'P0001';
  END IF;

  -- After the first reconciliation the opening balance is not user-editable.
  v_begin := CASE WHEN v_last_date IS NOT NULL THEN v_last_bal ELSE p_beginning_balance END;

  SELECT u.id INTO v_user FROM public.users u WHERE u.auth_user_id = auth.uid();

  INSERT INTO public.bank_reconciliations AS br (
    tenant_id, bank_account_id, statement_ending_date, statement_ending_balance,
    beginning_balance, service_charges, interest_earned, notes
  ) VALUES (
    v_tenant, p_bank_account_id, p_statement_ending_date, p_statement_ending_balance,
    v_begin, coalesce(p_service_charges, 0), coalesce(p_interest_earned, 0), p_notes
  )
  RETURNING br.id INTO v_recon;

  INSERT INTO public.reconciliation_transactions (reconciliation_id, journal_line_id, cleared)
  SELECT v_recon, jl.id, false
  FROM public.journal_lines jl
  JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  WHERE jl.account_id = p_bank_account_id
    AND je.tenant_id  = v_tenant
    AND je.status     = 'posted'
    AND je.entry_date <= p_statement_ending_date
    AND NOT EXISTS (
      SELECT 1
      FROM public.reconciliation_transactions prev
      JOIN public.bank_reconciliations pr ON pr.id = prev.reconciliation_id
      WHERE prev.journal_line_id = jl.id
        AND prev.cleared
        AND pr.status = 'reconciled'
    );
  GET DIAGNOSTICS v_count = ROW_COUNT;

  INSERT INTO public.reconciliation_logs (reconciliation_id, user_id, action, details)
  VALUES (v_recon, v_user, 'reconciliation_started',
          jsonb_build_object('candidate_lines', v_count, 'beginning_balance', v_begin,
                             'beginning_balance_forced', v_last_date IS NOT NULL));

  RETURN v_recon;
END;
$$;
REVOKE ALL ON FUNCTION public.start_bank_reconciliation(uuid, date, numeric, numeric, numeric, numeric, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.start_bank_reconciliation(uuid, date, numeric, numeric, numeric, numeric, text) TO authenticated, service_role;

-- ── Gap 1/2: complete ──────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.complete_bank_reconciliation(p_reconciliation_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_rec     public.bank_reconciliations%ROWTYPE;
  v_user    uuid;
  v_cleared numeric;
  v_diff    numeric;
  v_open    integer;
BEGIN
  SELECT * INTO v_rec FROM public.bank_reconciliations br WHERE br.id = p_reconciliation_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'RECON_NOT_FOUND: reconciliation not found' USING ERRCODE = 'P0002';
  END IF;
  PERFORM public.assert_tenant_access(v_rec.tenant_id);
  PERFORM public.assert_banking_writer();

  IF v_rec.status <> 'in_progress' OR v_rec.locked_at IS NOT NULL THEN
    RAISE EXCEPTION 'RECON_NOT_IN_PROGRESS: This reconciliation is already completed' USING ERRCODE = 'P0001';
  END IF;

  v_cleared := round(v_rec.beginning_balance + public.reconciliation_cleared_sum(v_rec.id), 2);
  v_diff    := round(v_rec.statement_ending_balance - v_cleared, 2);
  IF abs(v_diff) >= 0.005 THEN
    RAISE EXCEPTION 'RECON_NOT_BALANCED: Difference is % — it must be 0.00 to finish', to_char(v_diff, 'FM999G999G999G990D00')
      USING ERRCODE = 'P0001';
  END IF;

  IF public.fiscal_period_is_closed(v_rec.tenant_id, v_rec.statement_ending_date) THEN
    RAISE EXCEPTION 'RECON_PERIOD_CLOSED: The fiscal period containing % is closed',
      to_char(v_rec.statement_ending_date, 'DD/MM/YYYY') USING ERRCODE = 'P0001';
  END IF;

  SELECT count(*) INTO v_open
  FROM public.bank_feed_transactions bft
  WHERE bft.reconciliation_id = v_rec.id
    AND NOT bft.is_duplicate
    AND bft.status IN ('unmatched', 'suggested');
  IF v_open > 0 THEN
    RAISE EXCEPTION 'RECON_UNRESOLVED_FEED: % bank statement line(s) are still unmatched or only suggested. Match or delete them first.', v_open
      USING ERRCODE = 'P0001';
  END IF;

  SELECT u.id INTO v_user FROM public.users u WHERE u.auth_user_id = auth.uid();

  UPDATE public.bank_reconciliations br
     SET status          = 'reconciled',
         cleared_balance = v_cleared,
         difference      = 0,
         reconciled_by   = v_user,
         reconciled_at   = now(),
         locked_at       = now(),
         locked_by       = v_user
   WHERE br.id = v_rec.id;

  INSERT INTO public.reconciliation_logs (reconciliation_id, user_id, action, details)
  VALUES (v_rec.id, v_user, 'reconciliation_completed', jsonb_build_object('cleared_balance', v_cleared));

  RETURN jsonb_build_object('reconciliation_id', v_rec.id, 'cleared_balance', v_cleared, 'difference', 0);
END;
$$;
REVOKE ALL ON FUNCTION public.complete_bank_reconciliation(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.complete_bank_reconciliation(uuid) TO authenticated, service_role;

-- ── Gap 3: undo (latest only) ──────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.undo_bank_reconciliation(p_reconciliation_id uuid)
RETURNS void
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_rec  public.bank_reconciliations%ROWTYPE;
  v_user uuid;
BEGIN
  SELECT * INTO v_rec FROM public.bank_reconciliations br WHERE br.id = p_reconciliation_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'RECON_NOT_FOUND: reconciliation not found' USING ERRCODE = 'P0002';
  END IF;
  PERFORM public.assert_tenant_access(v_rec.tenant_id);
  PERFORM public.assert_banking_writer();

  IF v_rec.status <> 'reconciled' THEN
    RAISE EXCEPTION 'RECON_NOT_COMPLETED: Only a completed reconciliation can be undone' USING ERRCODE = 'P0001';
  END IF;

  IF EXISTS (SELECT 1 FROM public.bank_reconciliations o
             WHERE o.bank_account_id = v_rec.bank_account_id
               AND o.id <> v_rec.id
               AND o.status <> 'discarded'
               AND o.statement_ending_date > v_rec.statement_ending_date) THEN
    RAISE EXCEPTION 'RECON_NOT_LATEST: Only the latest reconciliation of this account can be undone. Undo or discard the later ones first.'
      USING ERRCODE = 'P0001';
  END IF;

  IF public.fiscal_period_is_closed(v_rec.tenant_id, v_rec.statement_ending_date) THEN
    RAISE EXCEPTION 'RECON_PERIOD_CLOSED: The fiscal period containing % is closed',
      to_char(v_rec.statement_ending_date, 'DD/MM/YYYY') USING ERRCODE = 'P0001';
  END IF;

  SELECT u.id INTO v_user FROM public.users u WHERE u.auth_user_id = auth.uid();

  -- Reopen first: child rows are frozen while the parent is not in progress.
  UPDATE public.bank_reconciliations br
     SET status          = 'in_progress',
         reconciled_by   = NULL,
         reconciled_at   = NULL,
         locked_at       = NULL,
         locked_by       = NULL,
         cleared_balance = 0,
         difference      = 0
   WHERE br.id = v_rec.id;

  UPDATE public.reconciliation_transactions rt
     SET cleared = false, cleared_date = NULL
   WHERE rt.reconciliation_id = v_rec.id AND rt.cleared;

  UPDATE public.bank_feed_transactions bft
     SET status = 'unmatched',
         matched_journal_line_id = NULL,
         match_type = NULL,
         match_confidence = NULL,
         match_metadata = NULL
   WHERE bft.reconciliation_id = v_rec.id
     AND bft.status <> 'unmatched';

  INSERT INTO public.reconciliation_logs (reconciliation_id, user_id, action)
  VALUES (v_rec.id, v_user, 'reconciliation_undone');
END;
$$;
REVOKE ALL ON FUNCTION public.undo_bank_reconciliation(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.undo_bank_reconciliation(uuid) TO authenticated, service_role;

-- ── Discard an in-progress reconciliation ──────────────────────────────────
CREATE OR REPLACE FUNCTION public.discard_bank_reconciliation(p_reconciliation_id uuid)
RETURNS void
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_rec  public.bank_reconciliations%ROWTYPE;
  v_user uuid;
BEGIN
  SELECT * INTO v_rec FROM public.bank_reconciliations br WHERE br.id = p_reconciliation_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'RECON_NOT_FOUND: reconciliation not found' USING ERRCODE = 'P0002';
  END IF;
  PERFORM public.assert_tenant_access(v_rec.tenant_id);
  PERFORM public.assert_banking_writer();

  IF v_rec.status <> 'in_progress' OR v_rec.locked_at IS NOT NULL THEN
    RAISE EXCEPTION 'RECON_NOT_IN_PROGRESS: Only an in-progress reconciliation can be discarded. Undo a completed one instead.'
      USING ERRCODE = 'P0001';
  END IF;

  SELECT u.id INTO v_user FROM public.users u WHERE u.auth_user_id = auth.uid();

  -- Soft discard. The row, its logs, adjustments, snapshots and invariant log
  -- stay as an audit trail (snapshots/invariant log are immutable by trigger, so
  -- a hard delete would fail anyway). The candidate lines and imported statement
  -- rows are released: both hold RESTRICT FKs to journal_lines and would
  -- otherwise block deleting/undoing those entries. Children first, while the
  -- parent is still in progress (guard_reconciliation_child_write).
  DELETE FROM public.reconciliation_transactions rt WHERE rt.reconciliation_id = v_rec.id;
  DELETE FROM public.bank_feed_transactions bft WHERE bft.reconciliation_id = v_rec.id;

  UPDATE public.bank_reconciliations br
     SET status = 'discarded'
   WHERE br.id = v_rec.id;

  INSERT INTO public.reconciliation_logs (reconciliation_id, user_id, action, details)
  VALUES (v_rec.id, v_user, 'reconciliation_discarded',
          jsonb_build_object('adjustment_entries', (SELECT coalesce(jsonb_agg(ra.journal_entry_id), '[]'::jsonb)
                                                    FROM public.reconciliation_adjustments ra
                                                    WHERE ra.reconciliation_id = v_rec.id)));
END;
$$;
REVOKE ALL ON FUNCTION public.discard_bank_reconciliation(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.discard_bank_reconciliation(uuid) TO authenticated, service_role;

-- ── Gap 1: adjustment (one transaction) ────────────────────────────────────
CREATE OR REPLACE FUNCTION public.add_reconciliation_adjustment(
  p_reconciliation_id uuid,
  p_account_id        uuid,
  p_amount            numeric,
  p_type              text,
  p_description       text,
  p_date              date
)
RETURNS uuid
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_rec      public.bank_reconciliations%ROWTYPE;
  v_user     uuid;
  v_adj      uuid := gen_random_uuid();
  v_je       uuid;
  v_bankline uuid;
  v_amount   numeric;
BEGIN
  SELECT * INTO v_rec FROM public.bank_reconciliations br WHERE br.id = p_reconciliation_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'RECON_NOT_FOUND: reconciliation not found' USING ERRCODE = 'P0002';
  END IF;
  PERFORM public.assert_tenant_access(v_rec.tenant_id);
  PERFORM public.assert_banking_writer();

  IF v_rec.status <> 'in_progress' OR v_rec.locked_at IS NOT NULL THEN
    RAISE EXCEPTION 'RECON_NOT_IN_PROGRESS: Adjustments can only be added to an in-progress reconciliation'
      USING ERRCODE = 'P0001';
  END IF;
  IF p_type IS NULL OR p_type NOT IN ('charge', 'interest') THEN
    RAISE EXCEPTION 'RECON_BAD_INPUT: adjustment type must be charge or interest' USING ERRCODE = '22023';
  END IF;
  v_amount := round(coalesce(p_amount, 0), 2);
  IF v_amount <= 0 THEN
    RAISE EXCEPTION 'RECON_BAD_INPUT: amount must be greater than zero' USING ERRCODE = '22023';
  END IF;
  IF p_date IS NULL OR coalesce(btrim(p_description), '') = '' THEN
    RAISE EXCEPTION 'RECON_BAD_INPUT: date and description are required' USING ERRCODE = '22023';
  END IF;
  IF p_account_id IS NULL OR p_account_id = v_rec.bank_account_id OR NOT EXISTS (
       SELECT 1 FROM public.accounts a WHERE a.id = p_account_id AND a.tenant_id = v_rec.tenant_id) THEN
    RAISE EXCEPTION 'RECON_BAD_ACCOUNT: choose an account of this company other than the bank account'
      USING ERRCODE = '22023';
  END IF;
  IF public.fiscal_period_is_closed(v_rec.tenant_id, p_date) THEN
    RAISE EXCEPTION 'RECON_PERIOD_CLOSED: The fiscal period containing % is closed', to_char(p_date, 'DD/MM/YYYY')
      USING ERRCODE = 'P0001';
  END IF;

  SELECT u.id INTO v_user FROM public.users u WHERE u.auth_user_id = auth.uid();

  INSERT INTO public.journal_entries AS je (
    tenant_id, description, entry_date, reference, created_by, status,
    source_type, source_id, is_system_generated, posted_at
  ) VALUES (
    v_rec.tenant_id, p_description, p_date, 'RECON-ADJ', v_user, 'posted',
    'reconciliation_adjustment', v_adj, true, now()
  )
  RETURNING je.id INTO v_je;

  IF p_type = 'charge' THEN
    -- Bank charge: Dr expense / Cr bank.
    INSERT INTO public.journal_lines (journal_entry_id, account_id, debit, credit)
      VALUES (v_je, p_account_id, v_amount, 0);
    INSERT INTO public.journal_lines (journal_entry_id, account_id, debit, credit)
      VALUES (v_je, v_rec.bank_account_id, 0, v_amount)
      RETURNING id INTO v_bankline;
  ELSE
    -- Interest earned: Dr bank / Cr income.
    INSERT INTO public.journal_lines (journal_entry_id, account_id, debit, credit)
      VALUES (v_je, v_rec.bank_account_id, v_amount, 0)
      RETURNING id INTO v_bankline;
    INSERT INTO public.journal_lines (journal_entry_id, account_id, debit, credit)
      VALUES (v_je, p_account_id, 0, v_amount);
  END IF;

  INSERT INTO public.reconciliation_adjustments (id, reconciliation_id, journal_entry_id, amount, description, adjustment_type)
  VALUES (v_adj, v_rec.id, v_je, v_amount, p_description, p_type);

  INSERT INTO public.reconciliation_transactions (reconciliation_id, journal_line_id, cleared, cleared_date)
  VALUES (v_rec.id, v_bankline, true, p_date)
  ON CONFLICT (reconciliation_id, journal_line_id)
    DO UPDATE SET cleared = true, cleared_date = EXCLUDED.cleared_date;

  INSERT INTO public.reconciliation_logs (reconciliation_id, user_id, action, details)
  VALUES (v_rec.id, v_user, 'adjustment_added',
          jsonb_build_object('type', p_type, 'amount', v_amount, 'journal_entry_id', v_je));

  RETURN v_adj;
END;
$$;
REVOKE ALL ON FUNCTION public.add_reconciliation_adjustment(uuid, uuid, numeric, text, text, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.add_reconciliation_adjustment(uuid, uuid, numeric, text, text, date) TO authenticated, service_role;

-- ── Gap 4: protect GL rows cleared in a completed reconciliation ────────────
CREATE OR REPLACE FUNCTION public.guard_reconciled_journal_entry()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE v_date date;
BEGIN
  SELECT br.statement_ending_date INTO v_date
  FROM public.journal_lines jl
  JOIN public.reconciliation_transactions rt ON rt.journal_line_id = jl.id AND rt.cleared
  JOIN public.bank_reconciliations br ON br.id = rt.reconciliation_id AND br.status = 'reconciled'
  WHERE jl.journal_entry_id = OLD.id
  LIMIT 1;
  IF v_date IS NOT NULL THEN
    RAISE EXCEPTION 'RECON_ENTRY_RECONCILED: This entry is part of a completed bank reconciliation (statement %). Undo that reconciliation first.',
      to_char(v_date, 'DD/MM/YYYY') USING ERRCODE = 'P0001';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_guard_reconciled_journal_entry ON public.journal_entries;
CREATE TRIGGER trg_guard_reconciled_journal_entry
  BEFORE UPDATE OF status ON public.journal_entries
  FOR EACH ROW
  WHEN (OLD.status = 'posted' AND NEW.status IS DISTINCT FROM 'posted')
  EXECUTE FUNCTION public.guard_reconciled_journal_entry();

CREATE OR REPLACE FUNCTION public.guard_reconciled_journal_line()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE v_date date;
BEGIN
  SELECT br.statement_ending_date INTO v_date
  FROM public.reconciliation_transactions rt
  JOIN public.bank_reconciliations br ON br.id = rt.reconciliation_id AND br.status = 'reconciled'
  WHERE rt.journal_line_id = OLD.id AND rt.cleared
  LIMIT 1;
  IF v_date IS NOT NULL THEN
    RAISE EXCEPTION 'RECON_ENTRY_RECONCILED: This line is part of a completed bank reconciliation (statement %). Undo that reconciliation first.',
      to_char(v_date, 'DD/MM/YYYY') USING ERRCODE = 'P0001';
  END IF;
  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_guard_reconciled_journal_line ON public.journal_lines;
CREATE TRIGGER trg_guard_reconciled_journal_line
  BEFORE UPDATE OF debit, credit, account_id, journal_entry_id OR DELETE ON public.journal_lines
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_reconciled_journal_line();

-- ── Gap 6: freeze child rows unless the parent is in progress ───────────────
CREATE OR REPLACE FUNCTION public.guard_reconciliation_child_write()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_recon  uuid;
  v_status text;
  v_locked timestamptz;
BEGIN
  v_recon := CASE WHEN TG_OP = 'DELETE' THEN OLD.reconciliation_id ELSE NEW.reconciliation_id END;
  IF v_recon IS NULL THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  SELECT br.status, br.locked_at INTO v_status, v_locked
  FROM public.bank_reconciliations br WHERE br.id = v_recon;

  -- Parent gone (cascade from discard) or still in progress: allowed.
  IF v_status IS NOT NULL AND (v_status <> 'in_progress' OR v_locked IS NOT NULL) THEN
    RAISE EXCEPTION 'RECON_LOCKED: This reconciliation is completed; undo it before changing its lines'
      USING ERRCODE = 'P0001';
  END IF;
  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_guard_recon_tx_write ON public.reconciliation_transactions;
CREATE TRIGGER trg_guard_recon_tx_write
  BEFORE INSERT OR UPDATE OR DELETE ON public.reconciliation_transactions
  FOR EACH ROW EXECUTE FUNCTION public.guard_reconciliation_child_write();

DROP TRIGGER IF EXISTS trg_guard_bank_feed_write ON public.bank_feed_transactions;
CREATE TRIGGER trg_guard_bank_feed_write
  BEFORE INSERT OR UPDATE OR DELETE ON public.bank_feed_transactions
  FOR EACH ROW EXECUTE FUNCTION public.guard_reconciliation_child_write();

-- ── Gap 6: policies ────────────────────────────────────────────────────────
-- bank_reconciliations + reconciliation_adjustments: RPC-only writes.
DROP POLICY IF EXISTS "Authorized users can manage reconciliations" ON public.bank_reconciliations;
DROP POLICY IF EXISTS "Users can view own tenant reconciliations" ON public.bank_reconciliations;
CREATE POLICY "Users can view own tenant reconciliations" ON public.bank_reconciliations
  FOR SELECT TO authenticated
  USING (tenant_id = (SELECT public.get_user_tenant_id()) OR (SELECT public.is_super_admin()));
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.bank_reconciliations FROM anon, authenticated;

DROP POLICY IF EXISTS "Authorized users can manage recon adjustments" ON public.reconciliation_adjustments;
DROP POLICY IF EXISTS "Users can view own tenant recon adjustments" ON public.reconciliation_adjustments;
CREATE POLICY "Users can view own tenant recon adjustments" ON public.reconciliation_adjustments
  FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM public.bank_reconciliations br
                 WHERE br.id = reconciliation_adjustments.reconciliation_id
                   AND (br.tenant_id = (SELECT public.get_user_tenant_id()) OR (SELECT public.is_super_admin()))));
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.reconciliation_adjustments FROM anon, authenticated;

-- reconciliation_transactions: caller-writable for banking writers (match-transactions
-- and useBankFeeds write as the user); frozen by trigger once completed.
DROP POLICY IF EXISTS "Authorized users can manage recon transactions" ON public.reconciliation_transactions;
DROP POLICY IF EXISTS "Users can view own tenant recon transactions" ON public.reconciliation_transactions;
CREATE POLICY "Users can view own tenant recon transactions" ON public.reconciliation_transactions
  FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM public.bank_reconciliations br
                 WHERE br.id = reconciliation_transactions.reconciliation_id
                   AND (br.tenant_id = (SELECT public.get_user_tenant_id()) OR (SELECT public.is_super_admin()))));
CREATE POLICY "Banking writers manage recon transactions" ON public.reconciliation_transactions
  FOR ALL TO authenticated
  USING ((SELECT public.can_write_banking())
         AND EXISTS (SELECT 1 FROM public.bank_reconciliations br
                     WHERE br.id = reconciliation_transactions.reconciliation_id
                       AND br.tenant_id = (SELECT public.get_user_tenant_id())))
  WITH CHECK ((SELECT public.can_write_banking())
              AND EXISTS (SELECT 1 FROM public.bank_reconciliations br
                          WHERE br.id = reconciliation_transactions.reconciliation_id
                            AND br.tenant_id = (SELECT public.get_user_tenant_id())));

DROP POLICY IF EXISTS "Authorized users can manage bank feed transactions" ON public.bank_feed_transactions;
DROP POLICY IF EXISTS "Users can view own tenant bank feed transactions" ON public.bank_feed_transactions;
CREATE POLICY "Users can view own tenant bank feed transactions" ON public.bank_feed_transactions
  FOR SELECT TO authenticated
  USING (tenant_id = (SELECT public.get_user_tenant_id()) OR (SELECT public.is_super_admin()));
CREATE POLICY "Banking writers manage bank feed transactions" ON public.bank_feed_transactions
  FOR ALL TO authenticated
  USING ((SELECT public.can_write_banking()) AND tenant_id = (SELECT public.get_user_tenant_id()))
  WITH CHECK ((SELECT public.can_write_banking()) AND tenant_id = (SELECT public.get_user_tenant_id()));

DROP POLICY IF EXISTS "Authorized users can insert recon logs" ON public.reconciliation_logs;
DROP POLICY IF EXISTS "Users can view own tenant recon logs" ON public.reconciliation_logs;
CREATE POLICY "Users can view own tenant recon logs" ON public.reconciliation_logs
  FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM public.bank_reconciliations br
                 WHERE br.id = reconciliation_logs.reconciliation_id
                   AND (br.tenant_id = (SELECT public.get_user_tenant_id()) OR (SELECT public.is_super_admin()))));
CREATE POLICY "Banking writers insert recon logs" ON public.reconciliation_logs
  FOR INSERT TO authenticated
  WITH CHECK ((SELECT public.can_write_banking())
              AND EXISTS (SELECT 1 FROM public.bank_reconciliations br
                          WHERE br.id = reconciliation_logs.reconciliation_id
                            AND br.tenant_id = (SELECT public.get_user_tenant_id())));
