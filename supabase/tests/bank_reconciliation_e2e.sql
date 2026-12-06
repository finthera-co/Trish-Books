-- ═══════════════════════════════════════════════════════════════════════════
-- BANK RECONCILIATION — end-to-end database test suite.
--
-- Covers start_bank_reconciliation (candidates, carry-forward, one in-progress
-- per account, no backdating, forced beginning balance, tenant isolation, role
-- check), the UNIQUE (reconciliation_id, journal_line_id) index, the single
-- cleared-balance formula, complete_bank_reconciliation (balanced / unresolved
-- feed / closed period, sets locked_at), the child-row freeze, the
-- reconciled-GL guards (void / edit / delete), add_reconciliation_adjustment
-- (atomic), discard_bank_reconciliation (soft) and undo_bank_reconciliation
-- (latest only, resets lines and feed rows), plus RPC-only writes on
-- bank_reconciliations. Every check RAISEs on failure. The run is rolled back.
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

-- Runs p_sql in a subtransaction (rolled back on error) and requires an error
-- whose message starts with p_prefix.
CREATE OR REPLACE FUNCTION pg_temp.raises(p_label text, p_sql text, p_prefix text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE v text;
BEGIN
  BEGIN
    EXECUTE p_sql;
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v = MESSAGE_TEXT;
  END;
  IF v IS NULL OR v NOT LIKE p_prefix || '%' THEN
    RAISE EXCEPTION 'FAIL[%]: got "%" expected an error starting %', p_label, coalesce(v, 'no error'), p_prefix;
  END IF;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.as_user(p_auth uuid)
RETURNS void LANGUAGE sql AS $$
  SELECT set_config('request.jwt.claims', json_build_object('sub', p_auth, 'role', 'authenticated')::text, true);
$$;

-- Add a user with the given role to a tenant; returns its auth id.
CREATE OR REPLACE FUNCTION pg_temp.new_user(p_tenant uuid, p_role text, p_email text)
RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE v_auth uuid := gen_random_uuid();
BEGIN
  INSERT INTO auth.users(id) VALUES (v_auth);
  ALTER TABLE public.users DISABLE TRIGGER enforce_user_insert;
  INSERT INTO public.users(tenant_id, email, first_name, last_name, role_id, auth_user_id)
    VALUES (p_tenant, p_email, 'Test', p_role, (SELECT id FROM public.roles WHERE role_name = p_role LIMIT 1), v_auth);
  ALTER TABLE public.users ENABLE TRIGGER enforce_user_insert;
  RETURN v_auth;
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
  a record; b record; v_std uuid;
  l_dec uuid; l_jan_out uuid; l_jan_in uuid; l_void uuid; l_feb uuid; l_feb2 uuid;
  je_jan_in uuid; je_feb2 uuid;
  r1 uuid; r2 uuid; r3 uuid; v_adj uuid; v_ok boolean; v_n int; v_res jsonb; v_date date; v_date2 date;
BEGIN
  SELECT * INTO a FROM pg_temp.new_tenant('Recon Alpha');
  SELECT * INTO b FROM pg_temp.new_tenant('Recon Beta');
  v_std := pg_temp.new_user(a.tenant_id, 'Standard User', 'std@recon.test');

  l_dec     := pg_temp.post(a.tenant_id, a.bank_id, a.exp_id, '2024-12-20',  -10);  -- stays uncleared
  l_jan_out := pg_temp.post(a.tenant_id, a.bank_id, a.exp_id, '2025-01-05', -100);
  l_jan_in  := pg_temp.post(a.tenant_id, a.bank_id, a.exp_id, '2025-01-10',  500);
  l_void    := pg_temp.post(a.tenant_id, a.bank_id, a.exp_id, '2025-01-15',  -30, 'voided');
  l_feb     := pg_temp.post(a.tenant_id, a.bank_id, a.exp_id, '2025-02-10',  -50);
  l_feb2    := pg_temp.post(a.tenant_id, a.bank_id, a.exp_id, '2025-02-12',   -5);
  SELECT journal_entry_id INTO je_jan_in FROM public.journal_lines WHERE id = l_jan_in;
  SELECT journal_entry_id INTO je_feb2   FROM public.journal_lines WHERE id = l_feb2;

  -- ══ 1. Start: candidates = posted, <= statement date, any age ═════════════
  PERFORM pg_temp.as_user(a.auth_id);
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
  PERFORM pg_temp.eq('start.first_beginning_is_user_entered',
    (SELECT beginning_balance FROM public.bank_reconciliations WHERE id = r1), 1000::numeric);

  -- One in progress per account.
  PERFORM pg_temp.raises('start.second_in_progress',
    format('SELECT public.start_bank_reconciliation(%L, %L, 0, 0)', a.bank_id, '2025-02-28'), 'RECON_IN_PROGRESS_EXISTS');

  -- ══ 2. Unique (reconciliation_id, journal_line_id) ════════════════════════
  v_ok := false;
  BEGIN
    INSERT INTO public.reconciliation_transactions(reconciliation_id, journal_line_id, cleared)
      VALUES (r1, l_jan_out, false);
  EXCEPTION WHEN unique_violation THEN v_ok := true;
  END;
  PERFORM pg_temp.eq('unique.duplicate_rejected', v_ok, true);

  INSERT INTO public.reconciliation_transactions(reconciliation_id, journal_line_id, cleared, cleared_date)
    VALUES (r1, l_jan_out, true, '2025-01-06')
    ON CONFLICT (reconciliation_id, journal_line_id) DO UPDATE SET cleared = EXCLUDED.cleared, cleared_date = EXCLUDED.cleared_date;
  INSERT INTO public.reconciliation_transactions(reconciliation_id, journal_line_id, cleared, cleared_date)
    VALUES (r1, l_jan_out, true, '2025-01-06')
    ON CONFLICT (reconciliation_id, journal_line_id) DO UPDATE SET cleared = EXCLUDED.cleared, cleared_date = EXCLUDED.cleared_date;
  PERFORM pg_temp.eq('unique.upsert_one_row',
    (SELECT count(*) FROM public.reconciliation_transactions WHERE reconciliation_id = r1 AND journal_line_id = l_jan_out)::int, 1);

  -- ══ 3. Formula + complete refusals ════════════════════════════════════════
  PERFORM pg_temp.eq('formula.partial', pg_temp.cleared_balance(r1), 900::numeric);
  PERFORM pg_temp.raises('complete.not_balanced',
    format('SELECT public.complete_bank_reconciliation(%L)', r1), 'RECON_NOT_BALANCED');

  UPDATE public.reconciliation_transactions SET cleared = true, cleared_date = '2025-01-11'
    WHERE reconciliation_id = r1 AND journal_line_id = l_jan_in;
  PERFORM pg_temp.eq('formula.balanced', pg_temp.cleared_balance(r1), 1400::numeric);

  -- An unmatched statement line blocks completion; a matched one does not.
  INSERT INTO public.bank_feed_transactions(tenant_id, reconciliation_id, bank_account_id, transaction_date, amount, status)
    VALUES (a.tenant_id, r1, a.bank_id, '2025-01-10', 500, 'unmatched');
  PERFORM pg_temp.raises('complete.unresolved_feed',
    format('SELECT public.complete_bank_reconciliation(%L)', r1), 'RECON_UNRESOLVED_FEED');
  UPDATE public.bank_feed_transactions SET status = 'matched', matched_journal_line_id = l_jan_in, match_type = 'exact'
    WHERE reconciliation_id = r1;

  -- Role check: a Standard User without banking permission cannot complete.
  PERFORM pg_temp.as_user(v_std);
  PERFORM pg_temp.raises('role.standard_user_forbidden',
    format('SELECT public.complete_bank_reconciliation(%L)', r1), 'RECON_FORBIDDEN');
  PERFORM pg_temp.as_user(a.auth_id);

  -- ══ 4. Complete ═══════════════════════════════════════════════════════════
  v_res := public.complete_bank_reconciliation(r1);
  PERFORM pg_temp.eq('complete.cleared_balance', (v_res->>'cleared_balance')::numeric, 1400::numeric);
  PERFORM pg_temp.eq('complete.status', (SELECT status FROM public.bank_reconciliations WHERE id = r1), 'reconciled');
  PERFORM pg_temp.eq('complete.locked', (SELECT locked_at IS NOT NULL AND reconciled_by = a.user_id
                                          FROM public.bank_reconciliations WHERE id = r1), true);
  PERFORM pg_temp.raises('complete.twice',
    format('SELECT public.complete_bank_reconciliation(%L)', r1), 'RECON_NOT_IN_PROGRESS');

  -- Child rows are frozen.
  PERFORM pg_temp.raises('locked.recon_tx_update',
    format('UPDATE public.reconciliation_transactions SET cleared = false WHERE reconciliation_id = %L', r1), 'RECON_LOCKED');
  PERFORM pg_temp.raises('locked.feed_update',
    format('UPDATE public.bank_feed_transactions SET status = %L WHERE reconciliation_id = %L', 'unmatched', r1), 'RECON_LOCKED');

  -- ══ 5. Reconciled GL rows cannot be voided, edited or deleted ═════════════
  PERFORM pg_temp.raises('gl.void_reconciled',
    format('UPDATE public.journal_entries SET status = %L WHERE id = %L', 'voided', je_jan_in), 'RECON_ENTRY_RECONCILED');
  PERFORM pg_temp.raises('gl.edit_reconciled_line',
    format('UPDATE public.journal_lines SET debit = 501 WHERE id = %L', l_jan_in), 'RECON_ENTRY_RECONCILED');
  PERFORM pg_temp.raises('gl.delete_reconciled_line',
    format('DELETE FROM public.journal_lines WHERE id = %L', l_jan_in), 'RECON_ENTRY_RECONCILED');

  -- journal_entry_reconciled_in: the pre-check post-invoice / post-credit-note /
  -- post-payment-received run before voiding. As the tenant's own user, then cross-tenant.
  EXECUTE 'SET LOCAL ROLE authenticated';
  v_date := public.journal_entry_reconciled_in(je_jan_in);
  v_date2 := public.journal_entry_reconciled_in(je_feb2);
  EXECUTE 'RESET ROLE';
  PERFORM pg_temp.eq('reconciled_in.date', v_date, '2025-01-31'::date);
  PERFORM pg_temp.eq('reconciled_in.unreconciled_null', v_date2, NULL::date);
  PERFORM pg_temp.as_user(b.auth_id);
  PERFORM pg_temp.raises('reconciled_in.cross_tenant',
    format('SELECT public.journal_entry_reconciled_in(%L)', je_jan_in), 'TENANT_ACCESS_DENIED');
  PERFORM pg_temp.as_user(a.auth_id);

  -- ══ 6. Next start: no backdating, beginning forced, carry-forward ═════════
  PERFORM pg_temp.raises('start.backdated',
    format('SELECT public.start_bank_reconciliation(%L, %L, 0, 0)', a.bank_id, '2025-01-31'), 'RECON_DATE_NOT_AFTER_LAST');
  r2 := public.start_bank_reconciliation(a.bank_id, '2025-02-28', 1335, 9999);
  PERFORM pg_temp.eq('start.beginning_forced',
    (SELECT beginning_balance FROM public.bank_reconciliations WHERE id = r2), 1400::numeric);
  PERFORM pg_temp.eq('carry.count',
    (SELECT count(*) FROM public.reconciliation_transactions WHERE reconciliation_id = r2)::int, 3);
  PERFORM pg_temp.eq('carry.uncleared_carried',
    (SELECT count(*) FROM public.reconciliation_transactions WHERE reconciliation_id = r2 AND journal_line_id = l_dec)::int, 1);
  PERFORM pg_temp.eq('carry.cleared_excluded',
    (SELECT count(*) FROM public.reconciliation_transactions
      WHERE reconciliation_id = r2 AND journal_line_id IN (l_jan_out, l_jan_in))::int, 0);

  -- A line only in an in-progress reconciliation can still be voided.
  UPDATE public.journal_entries SET status = 'voided' WHERE id = je_feb2;
  PERFORM pg_temp.eq('gl.void_in_progress_ok', (SELECT status FROM public.journal_entries WHERE id = je_feb2), 'voided');

  -- ══ 7. Adjustment: atomic ═════════════════════════════════════════════════
  v_n := (SELECT count(*) FROM public.journal_entries WHERE tenant_id = a.tenant_id)::int;
  PERFORM pg_temp.raises('adj.foreign_account',
    format('SELECT public.add_reconciliation_adjustment(%L, %L, 5, %L, %L, %L)', r2, b.exp_id, 'charge', 'fee', '2025-02-27'),
    'RECON_BAD_ACCOUNT');
  PERFORM pg_temp.eq('adj.no_orphan_je',
    (SELECT count(*) FROM public.journal_entries WHERE tenant_id = a.tenant_id)::int, v_n);
  v_adj := public.add_reconciliation_adjustment(r2, a.exp_id, 2.5, 'charge', 'Bank fee', '2025-02-27');
  PERFORM pg_temp.eq('adj.je_linked',
    (SELECT je.source_type FROM public.reconciliation_adjustments ra
       JOIN public.journal_entries je ON je.id = ra.journal_entry_id WHERE ra.id = v_adj), 'reconciliation_adjustment');
  PERFORM pg_temp.eq('adj.bank_line_cleared',
    (SELECT count(*) FROM public.reconciliation_transactions rt
       JOIN public.journal_lines jl ON jl.id = rt.journal_line_id
       JOIN public.reconciliation_adjustments ra ON ra.journal_entry_id = jl.journal_entry_id
      WHERE ra.id = v_adj AND rt.reconciliation_id = r2 AND rt.cleared AND jl.account_id = a.bank_id AND jl.credit = 2.5)::int, 1);

  -- ══ 8. Undo latest only; discard is soft ══════════════════════════════════
  PERFORM pg_temp.raises('undo.not_latest',
    format('SELECT public.undo_bank_reconciliation(%L)', r1), 'RECON_NOT_LATEST');
  PERFORM pg_temp.raises('discard.reconciled_refused',
    format('SELECT public.discard_bank_reconciliation(%L)', r1), 'RECON_NOT_IN_PROGRESS');

  INSERT INTO public.reconciliation_snapshots(tenant_id, reconciliation_id, bank_account_id, as_of_date,
      bank_balance, ledger_balance, cleared_balance, difference, bank_txn_count, ledger_line_count, payload, status, created_by)
    VALUES (a.tenant_id, r2, a.bank_id, '2025-02-28', 0, 0, 0, 0, 0, 0, '{}'::jsonb, 'draft', a.user_id);
  PERFORM public.discard_bank_reconciliation(r2);
  PERFORM pg_temp.eq('discard.status', (SELECT status FROM public.bank_reconciliations WHERE id = r2), 'discarded');
  PERFORM pg_temp.eq('discard.lines_released',
    (SELECT count(*) FROM public.reconciliation_transactions WHERE reconciliation_id = r2)::int, 0);
  PERFORM pg_temp.eq('discard.snapshot_kept',
    (SELECT count(*) FROM public.reconciliation_snapshots WHERE reconciliation_id = r2)::int, 1);
  PERFORM pg_temp.eq('discard.logged',
    (SELECT count(*) FROM public.reconciliation_logs WHERE reconciliation_id = r2 AND action = 'reconciliation_discarded')::int, 1);

  PERFORM public.undo_bank_reconciliation(r1);
  PERFORM pg_temp.eq('undo.reopened', (SELECT status = 'in_progress' AND locked_at IS NULL AND reconciled_at IS NULL
                                        FROM public.bank_reconciliations WHERE id = r1), true);
  PERFORM pg_temp.eq('undo.lines_uncleared',
    (SELECT count(*) FROM public.reconciliation_transactions WHERE reconciliation_id = r1 AND cleared)::int, 0);
  PERFORM pg_temp.eq('reconciled_in.after_undo_null', public.journal_entry_reconciled_in(je_jan_in), NULL::date);
  PERFORM pg_temp.eq('undo.feed_reset',
    (SELECT count(*) FROM public.bank_feed_transactions
      WHERE reconciliation_id = r1 AND status = 'unmatched' AND matched_journal_line_id IS NULL)::int, 1);
  -- No longer reconciled, so the entry can be voided again... but don't: re-clear and test the period lock.
  UPDATE public.reconciliation_transactions SET cleared = true WHERE reconciliation_id = r1 AND journal_line_id IN (l_jan_out, l_jan_in);
  UPDATE public.bank_feed_transactions SET status = 'matched' WHERE reconciliation_id = r1;

  -- ══ 9. Closed period blocks completion ════════════════════════════════════
  INSERT INTO public.fiscal_periods(tenant_id, name, period_start, period_end, status)
    VALUES (a.tenant_id, 'Jan 2025', '2025-01-01', '2025-01-31', 'closed');
  PERFORM pg_temp.raises('complete.period_closed',
    format('SELECT public.complete_bank_reconciliation(%L)', r1), 'RECON_PERIOD_CLOSED');

  -- ══ 10. As a real authenticated caller: isolation, RPC-only writes ════════
  PERFORM pg_temp.as_user(b.auth_id);
  EXECUTE 'SET LOCAL ROLE authenticated';
  r3 := public.start_bank_reconciliation(b.bank_id, '2025-03-31', 0, 0);
  v_ok := false;
  BEGIN
    PERFORM public.start_bank_reconciliation(a.bank_id, '2025-03-31', 0, 0);
  EXCEPTION WHEN OTHERS THEN
    v_ok := SQLERRM = 'TENANT_ACCESS_DENIED';
  END;
  -- Direct writes to bank_reconciliations are revoked: only the RPCs change it.
  BEGIN
    UPDATE public.bank_reconciliations SET status = 'reconciled', locked_at = now() WHERE id = r3;
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  EXECUTE 'RESET ROLE';
  PERFORM pg_temp.eq('auth.own_account_ok', (r3 IS NOT NULL), true);
  PERFORM pg_temp.eq('auth.log_user_is_users_id',
    (SELECT user_id FROM public.reconciliation_logs WHERE reconciliation_id = r3 AND action = 'reconciliation_started'), b.user_id);
  PERFORM pg_temp.eq('auth.cross_tenant_denied', v_ok, true);
  PERFORM pg_temp.eq('auth.direct_update_blocked',
    (SELECT status = 'in_progress' AND locked_at IS NULL FROM public.bank_reconciliations WHERE id = r3), true);

  PERFORM pg_temp.as_user(v_std);
  PERFORM pg_temp.raises('role.standard_user_cannot_start',
    format('SELECT public.start_bank_reconciliation(%L, %L, 0, 0)', a.bank_id, '2025-04-30'), 'RECON_FORBIDDEN');

  -- ══ 11. Feed status CHECK; `state` column gone ════════════════════════════
  PERFORM pg_temp.eq('feed.state_dropped',
    (SELECT count(*) FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'bank_feed_transactions' AND column_name = 'state')::int, 0);
  v_ok := false;
  BEGIN
    INSERT INTO public.bank_feed_transactions(tenant_id, reconciliation_id, bank_account_id, transaction_date, amount, status)
      VALUES (b.tenant_id, r3, b.bank_id, '2025-03-10', -50, 'cleared');
  EXCEPTION WHEN check_violation THEN v_ok := true;
  END;
  PERFORM pg_temp.eq('feed.bad_status_rejected', v_ok, true);

  RAISE NOTICE 'bank_reconciliation_e2e: ALL CHECKS PASSED';
END $main$;

SELECT 'bank_reconciliation_e2e: PASS' AS result;

ROLLBACK;
