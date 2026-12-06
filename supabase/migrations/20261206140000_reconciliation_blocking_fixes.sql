-- ═══════════════════════════════════════════════════════════════════════════
-- Bank reconciliation: fixes for the bugs that blocked a first real run.
--
-- 1. reconciliation_transactions had no unique (reconciliation_id, journal_line_id),
--    so every upsert(onConflict: "reconciliation_id,journal_line_id") in
--    reconcile-engine and _shared/ruleActions.ts failed at runtime.
-- 2. bank_feed_transactions carried two status columns: `status` (written by
--    match-transactions, the client hooks, read by the UI) and `state` (read and
--    written only by reconcile-engine). They drifted, so the engine saw AI-matched
--    rows as unmatched. `status` is now the only one; `state` is dropped. The lock
--    lives on bank_reconciliations.locked_at, not on feed rows.
-- 3. Starting a reconciliation pulled the bank account's entire history into the
--    browser and sent every line id back in one `.in()` query string, which breaks
--    past a few hundred lines. start_bank_reconciliation() does it server-side in
--    one transaction. There is deliberately no lower date bound: uncleared items
--    from earlier periods must carry forward.
-- ═══════════════════════════════════════════════════════════════════════════

-- ── 1. Unique line per reconciliation ──────────────────────────────────────
-- Keep the cleared copy if there is one, else the oldest.
DELETE FROM public.reconciliation_transactions rt
USING (
  SELECT d.id,
         row_number() OVER (PARTITION BY d.reconciliation_id, d.journal_line_id
                            ORDER BY d.cleared DESC, d.created_at, d.id) AS rn
  FROM public.reconciliation_transactions d
) dup
WHERE rt.id = dup.id AND dup.rn > 1;

CREATE UNIQUE INDEX IF NOT EXISTS reconciliation_transactions_recon_line_uniq
  ON public.reconciliation_transactions (reconciliation_id, journal_line_id);

-- Supports "already cleared in a completed reconciliation?" lookups by line.
CREATE INDEX IF NOT EXISTS idx_recon_tx_line_cleared
  ON public.reconciliation_transactions (journal_line_id) WHERE cleared;

-- ── 2. One status column on bank_feed_transactions ─────────────────────────
DROP INDEX IF EXISTS public.idx_bft_state;
ALTER TABLE public.bank_feed_transactions DROP COLUMN IF EXISTS state;  -- drops its CHECK too

ALTER TABLE public.bank_feed_transactions
  DROP CONSTRAINT IF EXISTS bank_feed_transactions_status_check;
ALTER TABLE public.bank_feed_transactions
  ADD CONSTRAINT bank_feed_transactions_status_check
  CHECK (status IN ('unmatched', 'suggested', 'matched', 'rule_matched'));

-- ── 3. start_bank_reconciliation ───────────────────────────────────────────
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
  v_tenant uuid;
  v_user   uuid;
  v_recon  uuid;
  v_count  integer;
BEGIN
  IF p_bank_account_id IS NULL OR p_statement_ending_date IS NULL
     OR p_statement_ending_balance IS NULL OR p_beginning_balance IS NULL THEN
    RAISE EXCEPTION 'RECON_BAD_INPUT: bank account, statement date, ending and beginning balance are required'
      USING ERRCODE = '22023';
  END IF;

  -- Tenant comes from the account row, never from the caller.
  SELECT a.tenant_id INTO v_tenant
  FROM public.accounts a
  WHERE a.id = p_bank_account_id;
  IF v_tenant IS NULL THEN
    RAISE EXCEPTION 'RECON_ACCOUNT_NOT_FOUND' USING ERRCODE = 'P0002';
  END IF;

  PERFORM public.assert_tenant_access(v_tenant);

  SELECT u.id INTO v_user
  FROM public.users u
  WHERE u.auth_user_id = auth.uid();

  INSERT INTO public.bank_reconciliations AS br (
    tenant_id, bank_account_id, statement_ending_date, statement_ending_balance,
    beginning_balance, service_charges, interest_earned, notes
  ) VALUES (
    v_tenant, p_bank_account_id, p_statement_ending_date, p_statement_ending_balance,
    p_beginning_balance, coalesce(p_service_charges, 0), coalesce(p_interest_earned, 0), p_notes
  )
  RETURNING br.id INTO v_recon;

  -- Candidates: every posted line on the account up to the statement date that has
  -- not been cleared in a completed reconciliation. No lower date bound on purpose.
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
  VALUES (v_recon, v_user, 'reconciliation_started', jsonb_build_object('candidate_lines', v_count));

  RETURN v_recon;
END;
$$;

REVOKE ALL ON FUNCTION public.start_bank_reconciliation(uuid, date, numeric, numeric, numeric, numeric, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.start_bank_reconciliation(uuid, date, numeric, numeric, numeric, numeric, text) TO authenticated, service_role;

COMMENT ON FUNCTION public.start_bank_reconciliation(uuid, date, numeric, numeric, numeric, numeric, text) IS
  'Creates a bank reconciliation and copies in its candidate ledger lines (posted, <= statement date, not cleared in a completed reconciliation) in one transaction.';
