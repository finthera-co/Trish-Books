-- ═══════════════════════════════════════════════════════════════════════════
-- REVERSAL MODEL — end-to-end database test.
--
-- Undoing a posted document = original stays posted (linked via reversed_by) +
-- a posted mirrored reversal; never void + reversal (reports skip voided
-- entries, so that undid documents twice). Covers: the pair nets to zero in the
-- report predicate; unpost + re-post shows the new total; idx_je_unique_source
-- refuses a second live entry but allows one after the original is reversed; a
-- reconciled receipt can be reversed while staying cleared; void_check; a plain
-- manual void still excludes the entry. Rolled back.
--
-- Run: supabase db query --remote --yes --file supabase/tests/reversal_model_e2e.sql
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


-- Signed balance of one account as the reports compute it (gl_account_balances,
-- rpc_trial_balance): posted, not voided. Reversed originals are counted.
CREATE OR REPLACE FUNCTION pg_temp.bal(p_account uuid)
RETURNS numeric LANGUAGE sql AS $$
  SELECT coalesce(sum(jl.debit - jl.credit), 0)
  FROM public.journal_lines jl JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  WHERE jl.account_id = p_account AND je.status = 'posted' AND je.voided_at IS NULL;
$$;

-- Mirror an entry the way the edge functions do (reversal_of + swapped lines) and
-- link the original via reversed_by. Returns the reversal id.
CREATE OR REPLACE FUNCTION pg_temp.reverse(p_orig uuid, p_source_type text, p_date date)
RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE v_rev uuid; o public.journal_entries%ROWTYPE;
BEGIN
  SELECT * INTO o FROM public.journal_entries WHERE id = p_orig;
  INSERT INTO public.journal_entries(tenant_id, description, entry_date, status, reference, reversal_of, source_type, source_id, is_system_generated)
    VALUES (o.tenant_id, 'Reversal', p_date, 'posted', o.reference, o.id, p_source_type, o.source_id, true) RETURNING id INTO v_rev;
  INSERT INTO public.journal_lines(journal_entry_id, account_id, debit, credit)
    SELECT v_rev, account_id, credit, debit FROM public.journal_lines WHERE journal_entry_id = o.id;
  UPDATE public.journal_entries SET reversed_by = v_rev WHERE id = o.id;
  RETURN v_rev;
END $$;

DO $main$
DECLARE
  a record; v_ar uuid; v_rev_acct uuid;
  inv uuid := gen_random_uuid();
  je1 uuid; je2 uuid; rv1 uuid; l_rcpt uuid; je_rcpt uuid; r1 uuid; v_ok boolean;
  v_voucher uuid; je_chk uuid; v_res jsonb; v_rev_chk uuid;
BEGIN
  SELECT * INTO a FROM pg_temp.new_tenant('Reversal Alpha');
  INSERT INTO public.accounts(tenant_id, account_code, account_name, account_type, account_path, account_level, normal_balance, is_active, is_postable)
    VALUES (a.tenant_id, '1200', 'AR', 'Asset', '1200 AR', 1, 'Debit', true, true) RETURNING id INTO v_ar;
  INSERT INTO public.accounts(tenant_id, account_code, account_name, account_type, account_path, account_level, normal_balance, is_active, is_postable)
    VALUES (a.tenant_id, '4000', 'Sales', 'Income', '4000 Sales', 1, 'Credit', true, true) RETURNING id INTO v_rev_acct;
  PERFORM pg_temp.as_user(a.auth_id);

  -- ══ 1. Invoice post → unpost (reverse) → re-post: the GL shows the NEW total ══
  INSERT INTO public.journal_entries(tenant_id, description, entry_date, status, source_type, source_id)
    VALUES (a.tenant_id, 'Invoice v1', '2025-03-01', 'posted', 'invoice', inv) RETURNING id INTO je1;
  INSERT INTO public.journal_lines(journal_entry_id, account_id, debit, credit) VALUES (je1, v_ar, 1000, 0), (je1, v_rev_acct, 0, 1000);

  -- A second live 'invoice' entry for the same source is refused while the first is live.
  v_ok := false;
  BEGIN
    INSERT INTO public.journal_entries(tenant_id, description, entry_date, status, source_type, source_id)
      VALUES (a.tenant_id, 'dup', '2025-03-02', 'posted', 'invoice', inv);
  EXCEPTION WHEN unique_violation THEN v_ok := true;
  END;
  PERFORM pg_temp.eq('index.second_live_refused', v_ok, true);

  rv1 := pg_temp.reverse(je1, 'invoice_reversal', '2025-03-01');
  PERFORM pg_temp.eq('unpost.original_stays_posted', (SELECT status FROM public.journal_entries WHERE id = je1), 'posted');
  PERFORM pg_temp.eq('unpost.ar_nets_zero', pg_temp.bal(v_ar), 0::numeric);

  -- Re-post with a new total: allowed because the original is reversed.
  INSERT INTO public.journal_entries(tenant_id, description, entry_date, status, source_type, source_id)
    VALUES (a.tenant_id, 'Invoice v2', '2025-03-01', 'posted', 'invoice', inv) RETURNING id INTO je2;
  INSERT INTO public.journal_lines(journal_entry_id, account_id, debit, credit) VALUES (je2, v_ar, 1200, 0), (je2, v_rev_acct, 0, 1200);
  PERFORM pg_temp.eq('repost.ar_is_new_total', pg_temp.bal(v_ar), 1200::numeric);
  PERFORM pg_temp.eq('repost.revenue_is_new_total', pg_temp.bal(v_rev_acct), -1200::numeric);

  -- Void the invoice (reverse the live entry): everything nets to zero.
  PERFORM pg_temp.reverse(je2, 'invoice_reversal', '2025-03-05');
  PERFORM pg_temp.eq('void.ar_zero', pg_temp.bal(v_ar), 0::numeric);
  PERFORM pg_temp.eq('void.revenue_zero', pg_temp.bal(v_rev_acct), 0::numeric);

  -- ══ 2. A reconciled receipt can be reversed; its original stays cleared ══
  l_rcpt := pg_temp.post(a.tenant_id, a.bank_id, v_ar, '2025-03-10', 500);
  SELECT journal_entry_id INTO je_rcpt FROM public.journal_lines WHERE id = l_rcpt;
  r1 := public.start_bank_reconciliation(a.bank_id, '2025-03-31', 500, 0);
  UPDATE public.reconciliation_transactions SET cleared = true WHERE reconciliation_id = r1;
  PERFORM public.complete_bank_reconciliation(r1);
  PERFORM pg_temp.reverse(je_rcpt, 'payment_reversal', '2025-04-02');
  PERFORM pg_temp.eq('recon.reversal_allowed', (SELECT reversed_by IS NOT NULL AND status = 'posted' FROM public.journal_entries WHERE id = je_rcpt), true);
  PERFORM pg_temp.eq('recon.bank_nets_zero', pg_temp.bal(a.bank_id), 0::numeric);
  PERFORM pg_temp.eq('recon.original_still_cleared',
    (SELECT cleared FROM public.reconciliation_transactions WHERE reconciliation_id = r1 AND journal_line_id = l_rcpt), true);
  -- A direct void of that reconciled original is still refused.
  PERFORM pg_temp.raises('recon.direct_void_refused',
    format('UPDATE public.journal_entries SET status = %L WHERE id = %L', 'voided', je_rcpt), 'RECON_ENTRY_RECONCILED');

  -- ══ 3. void_check uses the reversal model ═════════════════════════════════
  l_rcpt := pg_temp.post(a.tenant_id, a.bank_id, a.exp_id, '2025-04-05', -75);
  SELECT journal_entry_id INTO je_chk FROM public.journal_lines WHERE id = l_rcpt;
  INSERT INTO public.payment_vouchers(tenant_id, voucher_number, payment_account_id, total_amount, journal_entry_id, status, payment_date)
    VALUES (a.tenant_id, 'PV-T1', a.bank_id, 75, je_chk, 'posted', '2025-04-05') RETURNING id INTO v_voucher;
  v_res := public.void_check(v_voucher, 'test');
  v_rev_chk := (v_res->>'reversal_journal_entry_id')::uuid;
  PERFORM pg_temp.eq('check.original_posted_and_linked',
    (SELECT status = 'posted' AND reversed_by = v_rev_chk FROM public.journal_entries WHERE id = je_chk), true);
  PERFORM pg_temp.eq('check.reversal_links_back', (SELECT reversal_of FROM public.journal_entries WHERE id = v_rev_chk), je_chk);
  PERFORM pg_temp.eq('check.bank_nets_zero', pg_temp.bal(a.bank_id), 0::numeric);
  PERFORM pg_temp.eq('check.expense_nets_zero', pg_temp.bal(a.exp_id), 0::numeric);

  -- ══ 4. A plain manual void still excludes the entry ═══════════════════════
  l_rcpt := pg_temp.post(a.tenant_id, a.bank_id, a.exp_id, '2025-04-10', -40);
  SELECT journal_entry_id INTO je1 FROM public.journal_lines WHERE id = l_rcpt;
  UPDATE public.journal_entries SET status = 'voided', voided_at = now() WHERE id = je1;
  PERFORM pg_temp.eq('manual_void.excluded', pg_temp.bal(a.exp_id), 0::numeric);

  RAISE NOTICE 'reversal_model_e2e: ALL CHECKS PASSED';
END $main$;

SELECT 'reversal_model_e2e: PASS' AS result;

ROLLBACK;
