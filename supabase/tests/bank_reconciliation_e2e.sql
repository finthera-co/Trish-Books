-- ═══════════════════════════════════════════════════════════════════════════
-- BANK RECONCILIATION — end-to-end database test suite.
--
-- Covers start_bank_reconciliation (candidate selection, carry-forward, logging,
-- tenant isolation), the UNIQUE (reconciliation_id, journal_line_id) index the
-- edge functions upsert against, the single cleared-balance formula, and the
-- bank_feed_transactions status CHECK (the old `state` column is gone).
-- Every check RAISEs on failure. The whole run is rolled back.
--
-- Run:  psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/bank_reconciliation_e2e.sql
--   or: supabase db query --linked --file supabase/tests/bank_reconciliation_e2e.sql
-- ═══════════════════════════════════════════════════════════════════════════

BEGIN;

CREATE OR REPLACE FUNCTION pg_temp.eq(p_label text, p_got anyelement, p_want anyelement)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'FAIL[%]: got % expected %', p_label, p_got, p_want;
  END IF;
END $$;

-- Provision a tenant with a Primary Admin user, a bank account and an expense account.
CREATE OR REPLACE FUNCTION pg_temp.new_tenant(p_name text,
  OUT tenant_id uuid, OUT user_id uuid, OUT auth_id uuid, OUT bank_id uuid, OUT exp_id uuid)
LANGUAGE plpgsql AS $$
DECLARE v_role uuid;
BEGIN
  SELECT id INTO v_role FROM public.roles WHERE role_name = 'Primary Admin' LIMIT 1;
  auth_id := gen_random_uuid();
  INSERT INTO auth.users(id) VALUES (auth_id);
  INSERT INTO public.tenants(company_name) VALUES (p_name) RETURNING id INTO tenant_id;
  ALTER TABLE public.users DISABLE TRIGGER enforce_user_insert;
  INSERT INTO public.users(tenant_id, email, first_name, last_name, role_id, auth_user_id)
    VALUES (tenant_id, lower(replace(p_name,' ','')) || '@recon.test', p_name, 'Admin', v_role, auth_id)
    RETURNING id INTO user_id;
  ALTER TABLE public.users ENABLE TRIGGER enforce_user_insert;
  INSERT INTO public.accounts(tenant_id, account_code, account_name, account_type, account_subtype,
                              account_path, account_level, normal_balance, is_active, is_postable)
    VALUES (tenant_id, '1100', 'Bank', 'Asset', 'Bank', '1100 Bank', 1, 'Debit', true, true)
    RETURNING id INTO bank_id;
  INSERT INTO public.accounts(tenant_id, account_code, account_name, account_type,
                              account_path, account_level, normal_balance, is_active, is_postable)
    VALUES (tenant_id, '6100', 'Bank Charges', 'Expense', '6100 Bank Charges', 1, 'Debit', true, true)
    RETURNING id INTO exp_id;
END $$;

-- Post a two-line JE touching the bank. p_amount > 0 = money in (Dr bank),
-- < 0 = money out (Cr bank). Returns the bank-side journal_lines.id.
CREATE OR REPLACE FUNCTION pg_temp.post(p_tenant uuid, p_bank uuid, p_other uuid,
  p_date date, p_amount numeric, p_status text DEFAULT 'posted')
RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE v_je uuid; v_line uuid; v_abs numeric := abs(p_amount);
BEGIN
  INSERT INTO public.journal_entries(tenant_id, description, entry_date, status, reference)
    VALUES (p_tenant, 'recon test ' || p_amount, p_date, p_status, 'RT-' || p_date)
    RETURNING id INTO v_je;
  INSERT INTO public.journal_lines(journal_entry_id, account_id, debit, credit)
    VALUES (v_je, p_bank, CASE WHEN p_amount > 0 THEN v_abs ELSE 0 END, CASE WHEN p_amount < 0 THEN v_abs ELSE 0 END)
    RETURNING id INTO v_line;
  INSERT INTO public.journal_lines(journal_entry_id, account_id, debit, credit)
    VALUES (v_je, p_other, CASE WHEN p_amount < 0 THEN v_abs ELSE 0 END, CASE WHEN p_amount > 0 THEN v_abs ELSE 0 END);
  RETURN v_line;
END $$;

-- The one cleared-balance formula (mirrors ReconciliationWorkspace + reconcile-engine).
CREATE OR REPLACE FUNCTION pg_temp.cleared_balance(p_recon uuid)
RETURNS numeric LANGUAGE sql AS $$
  SELECT br.beginning_balance + coalesce((
    SELECT sum(jl.debit - jl.credit)
    FROM public.reconciliation_transactions rt
    JOIN public.journal_lines jl ON jl.id = rt.journal_line_id
    WHERE rt.reconciliation_id = p_recon AND rt.cleared), 0)
  FROM public.bank_reconciliations br WHERE br.id = p_recon;
$$;

DO $main$
DECLARE
  a record; b record;
  l_dec uuid; l_jan_out uuid; l_jan_in uuid; l_void uuid; l_feb uuid;
  r1 uuid; r2 uuid; r3 uuid; v_msg text; v_ok boolean;
BEGIN
  SELECT * INTO a FROM pg_temp.new_tenant('Recon Alpha');
  SELECT * INTO b FROM pg_temp.new_tenant('Recon Beta');

  l_dec     := pg_temp.post(a.tenant_id, a.bank_id, a.exp_id, '2024-12-20',  -10);  -- stays uncleared
  l_jan_out := pg_temp.post(a.tenant_id, a.bank_id, a.exp_id, '2025-01-05', -100);
  l_jan_in  := pg_temp.post(a.tenant_id, a.bank_id, a.exp_id, '2025-01-10',  500);
  l_void    := pg_temp.post(a.tenant_id, a.bank_id, a.exp_id, '2025-01-15',  -30, 'voided');
  l_feb     := pg_temp.post(a.tenant_id, a.bank_id, a.exp_id, '2025-02-10',  -50);

  -- ══ 1. Start: candidates = posted, <= statement date, any age ═════════════
  PERFORM set_config('request.jwt.claims', json_build_object('sub', a.auth_id, 'role', 'authenticated')::text, true);
  r1 := public.start_bank_reconciliation(a.bank_id, '2025-01-31', 1400, 1000);
  PERFORM pg_temp.eq('start.tenant', (SELECT tenant_id FROM public.bank_reconciliations WHERE id = r1), a.tenant_id);
  PERFORM pg_temp.eq('start.candidate_count',
    (SELECT count(*) FROM public.reconciliation_transactions WHERE reconciliation_id = r1)::int, 3);
  PERFORM pg_temp.eq('start.no_voided',
    (SELECT count(*) FROM public.reconciliation_transactions WHERE reconciliation_id = r1 AND journal_line_id = l_void)::int, 0);
  PERFORM pg_temp.eq('start.no_future',
    (SELECT count(*) FROM public.reconciliation_transactions WHERE reconciliation_id = r1 AND journal_line_id = l_feb)::int, 0);
  PERFORM pg_temp.eq('start.none_cleared',
    (SELECT count(*) FROM public.reconciliation_transactions WHERE reconciliation_id = r1 AND cleared)::int, 0);
  PERFORM pg_temp.eq('start.logged',
    (SELECT (details->>'candidate_lines')::int FROM public.reconciliation_logs
      WHERE reconciliation_id = r1 AND action = 'reconciliation_started'), 3);

  -- ══ 2. Unique (reconciliation_id, journal_line_id) ════════════════════════
  v_ok := false;
  BEGIN
    INSERT INTO public.reconciliation_transactions(reconciliation_id, journal_line_id, cleared)
      VALUES (r1, l_jan_out, false);
  EXCEPTION WHEN unique_violation THEN v_ok := true;
  END;
  PERFORM pg_temp.eq('unique.duplicate_rejected', v_ok, true);

  -- The upsert the edge functions issue: twice, still one row, now cleared.
  INSERT INTO public.reconciliation_transactions(reconciliation_id, journal_line_id, cleared, cleared_date)
    VALUES (r1, l_jan_out, true, '2025-01-06')
    ON CONFLICT (reconciliation_id, journal_line_id) DO UPDATE SET cleared = EXCLUDED.cleared, cleared_date = EXCLUDED.cleared_date;
  INSERT INTO public.reconciliation_transactions(reconciliation_id, journal_line_id, cleared, cleared_date)
    VALUES (r1, l_jan_out, true, '2025-01-06')
    ON CONFLICT (reconciliation_id, journal_line_id) DO UPDATE SET cleared = EXCLUDED.cleared, cleared_date = EXCLUDED.cleared_date;
  PERFORM pg_temp.eq('unique.upsert_one_row',
    (SELECT count(*) FROM public.reconciliation_transactions WHERE reconciliation_id = r1 AND journal_line_id = l_jan_out)::int, 1);

  -- ══ 3. Cleared-balance formula ════════════════════════════════════════════
  -- 1000 − 100 = 900 so far; difference = 1400 − 900 = 500.
  PERFORM pg_temp.eq('formula.partial', pg_temp.cleared_balance(r1), 900::numeric);
  UPDATE public.reconciliation_transactions SET cleared = true, cleared_date = '2025-01-11'
    WHERE reconciliation_id = r1 AND journal_line_id = l_jan_in;
  -- 1000 − 100 + 500 = 1400; difference 0. The December −10 stays uncleared.
  PERFORM pg_temp.eq('formula.balanced', pg_temp.cleared_balance(r1), 1400::numeric);
  PERFORM pg_temp.eq('formula.difference',
    (SELECT statement_ending_balance FROM public.bank_reconciliations WHERE id = r1) - pg_temp.cleared_balance(r1), 0::numeric);

  -- ══ 4. Carry-forward: next reconciliation excludes lines cleared in a completed one
  UPDATE public.bank_reconciliations SET status = 'reconciled', cleared_balance = 1400 WHERE id = r1;
  r2 := public.start_bank_reconciliation(a.bank_id, '2025-02-28', 1340, 1400);
  PERFORM pg_temp.eq('carry.count',
    (SELECT count(*) FROM public.reconciliation_transactions WHERE reconciliation_id = r2)::int, 2);
  PERFORM pg_temp.eq('carry.uncleared_carried',
    (SELECT count(*) FROM public.reconciliation_transactions WHERE reconciliation_id = r2 AND journal_line_id = l_dec)::int, 1);
  PERFORM pg_temp.eq('carry.cleared_excluded',
    (SELECT count(*) FROM public.reconciliation_transactions
      WHERE reconciliation_id = r2 AND journal_line_id IN (l_jan_out, l_jan_in))::int, 0);
  PERFORM pg_temp.eq('carry.february_included',
    (SELECT count(*) FROM public.reconciliation_transactions WHERE reconciliation_id = r2 AND journal_line_id = l_feb)::int, 1);

  -- ══ 5. Tenant isolation as a real authenticated caller ════════════════════
  EXECUTE 'SET LOCAL ROLE authenticated';
  -- Own account works and the log is attributed to users.id, not auth.uid().
  r3 := public.start_bank_reconciliation(a.bank_id, '2025-03-31', 0, 0);
  EXECUTE 'RESET ROLE';
  PERFORM pg_temp.eq('auth.own_account_ok', (r3 IS NOT NULL), true);
  PERFORM pg_temp.eq('auth.log_user_is_users_id',
    (SELECT user_id FROM public.reconciliation_logs WHERE reconciliation_id = r3 AND action = 'reconciliation_started'), a.user_id);

  PERFORM set_config('request.jwt.claims', json_build_object('sub', b.auth_id, 'role', 'authenticated')::text, true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  v_msg := NULL;
  BEGIN
    PERFORM public.start_bank_reconciliation(a.bank_id, '2025-03-31', 0, 0);
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_msg = MESSAGE_TEXT;
  END;
  EXECUTE 'RESET ROLE';
  PERFORM pg_temp.eq('auth.cross_tenant_denied', v_msg, 'TENANT_ACCESS_DENIED');

  -- ══ 6. Feed status CHECK; `state` column gone ═════════════════════════════
  PERFORM pg_temp.eq('feed.state_dropped',
    (SELECT count(*) FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'bank_feed_transactions' AND column_name = 'state')::int, 0);
  v_ok := false;
  BEGIN
    INSERT INTO public.bank_feed_transactions(tenant_id, reconciliation_id, bank_account_id, transaction_date, amount, status)
      VALUES (a.tenant_id, r2, a.bank_id, '2025-02-10', -50, 'cleared');
  EXCEPTION WHEN check_violation THEN v_ok := true;
  END;
  PERFORM pg_temp.eq('feed.bad_status_rejected', v_ok, true);
  INSERT INTO public.bank_feed_transactions(tenant_id, reconciliation_id, bank_account_id, transaction_date, amount, status)
    VALUES (a.tenant_id, r2, a.bank_id, '2025-02-10', -50, 'rule_matched');

  RAISE NOTICE 'bank_reconciliation_e2e: ALL CHECKS PASSED';
END $main$;

SELECT 'bank_reconciliation_e2e: PASS' AS result;

ROLLBACK;
