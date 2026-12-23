-- Petty cash controls (migration 20261223160000): amount checks, Banking-edit
-- authorization, segregation of duties, approved_by, reverse_pcr,
-- reverse_pc_count, post_pc_transfer, post_pc_opening_float.
-- Run: npx supabase db query --linked --file supabase/tests/petty_cash_controls.sql
-- Everything rolls back. Every row of the final SELECT should read PASS.
--
-- The fixture user is a Company Admin. Role cases switch that user's role inside
-- the transaction: Accountant + banking full_access (writer, not admin) and
-- Reports Only (no write access).

BEGIN;

CREATE TEMP TABLE probe (k TEXT, expected TEXT, actual TEXT) ON COMMIT DROP;
GRANT INSERT, SELECT ON probe TO authenticated;

CREATE FUNCTION public._pc_try(p_sql text) RETURNS text LANGUAGE plpgsql AS $f$
DECLARE v_msg text;
BEGIN
  EXECUTE p_sql;
  RETURN 'ok';
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS v_msg = MESSAGE_TEXT;
  RETURN split_part(v_msg, ':', 1);
END $f$;
GRANT EXECUTE ON FUNCTION public._pc_try(text) TO authenticated;

DO $t$
DECLARE
  v_tenant UUID := 'e5e960b0-1072-408f-bc53-8981830ce596';
  v_fund   UUID := '0b63e91f-0490-4805-9733-17b06b1301f1';
  v_user   UUID := '44188d64-f979-4e85-939d-85743096cd74';
  v_jwt    TEXT := '{"sub":"17aaf884-a9c6-45b7-b6a3-de9d5268c329","role":"authenticated"}';
  v_admin_role UUID; v_acct_role UUID; v_ro_role UUID;
  v_gl UUID; v_obe UUID; v_exp UUID; v_bank UUID; v_gl2 UUID; v_fund2 UUID;
  v_adj NUMERIC; v_bal NUMERIC; v_bal2 NUMERIC; v_open NUMERIC;
  v_v UUID; v_v2 UUID; v_rep UUID; v_rep_je UUID; v_rev UUID; v_cnt UUID; v_tr UUID; v_ob UUID;
  v_imp JSONB;
BEGIN
  SELECT role_id INTO v_admin_role FROM users WHERE id = v_user;
  SELECT id INTO v_acct_role FROM roles WHERE role_name = 'Accountant';
  SELECT id INTO v_ro_role   FROM roles WHERE role_name = 'Reports Only';
  SELECT account_id INTO v_gl FROM petty_cash_accounts WHERE id = v_fund;
  SELECT id INTO v_obe FROM accounts WHERE tenant_id = v_tenant AND account_code = '3900';
  SELECT id INTO v_exp FROM accounts WHERE tenant_id = v_tenant AND account_code = '6020';

  -- Bank account and a second fund (fixtures).
  INSERT INTO accounts (tenant_id, account_code, account_name, account_type, is_postable, is_active)
  VALUES (v_tenant, '1092', 'Fixture Bank', 'Asset', true, true) RETURNING id INTO v_bank;
  INSERT INTO accounts (tenant_id, account_code, account_name, account_type, is_postable, is_active)
  VALUES (v_tenant, '1093', 'Fixture Fund Two GL', 'Asset', true, true) RETURNING id INTO v_gl2;
  INSERT INTO petty_cash_accounts (tenant_id, account_id, account_name, float_amount, is_active)
  VALUES (v_tenant, v_gl2, 'Fixture Fund Two', 10000, true) RETURNING id INTO v_fund2;

  -- Fund to exactly 20,000 (the import and the RPCs open from the all-time balance).
  SELECT 20000 - coalesce(sum(jl.debit - jl.credit), 0) INTO v_adj
  FROM journal_lines jl JOIN journal_entries je ON je.id = jl.journal_entry_id
  WHERE jl.account_id = v_gl AND je.status = 'posted';
  INSERT INTO journal_entries (id, tenant_id, entry_date, description, status, entry_type, is_system_generated, posted_at)
  VALUES ('44444444-4444-4444-4444-444444444444', v_tenant, '2026-01-01', 'fixture float', 'posted', 'manual', true, now());
  INSERT INTO journal_lines (journal_entry_id, tenant_id, account_id, debit, credit)
  VALUES ('44444444-4444-4444-4444-444444444444', v_tenant, v_gl,  greatest(v_adj, 0), greatest(-v_adj, 0)),
         ('44444444-4444-4444-4444-444444444444', v_tenant, v_obe, greatest(-v_adj, 0), greatest(v_adj, 0));

  -- ── amount integrity ─────────────────────────────────────────────────────
  SET LOCAL role authenticated;
  PERFORM set_config('request.jwt.claims', v_jwt, true);
  INSERT INTO petty_cash_vouchers (tenant_id, voucher_number, date, paid_to, total_amount,
                                   petty_cash_account_id, prepared_by, status)
  VALUES (v_tenant, 'x', '2026-03-01', 'Nimal', 500, v_fund, NULL, 'draft')
  RETURNING id INTO v_v;
  INSERT INTO probe VALUES
    ('negative line refused', 'new row for relation "petty_cash_voucher_lines" violates check constraint "pcv_lines_amount_positive"',
      _pc_try(format('INSERT INTO petty_cash_voucher_lines (voucher_id, line_no, date, description, account_id, amount) VALUES (%L, 1, %L, %L, %L, -500)',
                     v_v, '2026-03-01', 'x', v_exp))),
    ('prepared_by forced to caller', v_user::text, (SELECT prepared_by::text FROM petty_cash_vouchers WHERE id = v_v));
  INSERT INTO petty_cash_voucher_lines (voucher_id, line_no, date, description, account_id, amount)
  VALUES (v_v, 1, '2026-03-01', 'tea', v_exp, 500);

  -- ── segregation of duties (admin flips it on) ────────────────────────────
  UPDATE petty_cash_accounts SET require_separate_approver = true WHERE id = v_fund;
  INSERT INTO probe VALUES
    ('own voucher refused when SoD on', 'SAME_APPROVER', _pc_try(format('SELECT post_pcv(%L)', v_v)));
  RESET ROLE;
  -- Another person prepared it (simulated: preparer unknown/other).
  UPDATE petty_cash_vouchers SET prepared_by = NULL WHERE id = v_v;
  SET LOCAL role authenticated;
  PERFORM set_config('request.jwt.claims', v_jwt, true);
  PERFORM post_pcv(v_v);
  INSERT INTO probe VALUES
    ('approved_by recorded', v_user::text, (SELECT approved_by::text FROM petty_cash_vouchers WHERE id = v_v)),
    ('approval audited', '1', (SELECT count(*)::text FROM audit_logs WHERE record_id = v_v AND action = 'Petty Cash Voucher Approved'));
  UPDATE petty_cash_accounts SET require_separate_approver = false WHERE id = v_fund;
  RESET ROLE;

  -- ── non-admin writer: Accountant with banking full_access ────────────────
  UPDATE users SET role_id = v_acct_role WHERE id = v_user;
  INSERT INTO user_permissions (user_id, module_name, permission_level) VALUES (v_user, 'banking', 'full_access');
  SET LOCAL role authenticated;
  PERFORM set_config('request.jwt.claims', v_jwt, true);
  INSERT INTO probe VALUES
    ('non-admin cannot change SoD', 'PC_ADMIN_ONLY',
      _pc_try(format('UPDATE petty_cash_accounts SET require_separate_approver = true WHERE id = %L', v_fund))),
    ('non-admin cannot post opening float', 'PC_ADMIN_ONLY',
      _pc_try(format('SELECT post_pc_opening_float(%L, 1000, %L)', v_fund2, '2026-01-01'))),
    ('non-admin writer can create a draft', 'ok',
      _pc_try(format('INSERT INTO petty_cash_vouchers (tenant_id, voucher_number, date, paid_to, total_amount, petty_cash_account_id, status) VALUES (%L, %L, %L, %L, 1, %L, %L)',
                     v_tenant, 'x', '2026-03-02', 'a', v_fund, 'draft')));
  RESET ROLE;
  DELETE FROM user_permissions WHERE user_id = v_user AND module_name = 'banking';

  -- ── no write access: Reports Only ────────────────────────────────────────
  UPDATE users SET role_id = v_ro_role WHERE id = v_user;
  SET LOCAL role authenticated;
  PERFORM set_config('request.jwt.claims', v_jwt, true);
  INSERT INTO probe VALUES
    ('read-only cannot create voucher', 'new row violates row-level security policy for table "petty_cash_vouchers"',
      _pc_try(format('INSERT INTO petty_cash_vouchers (tenant_id, voucher_number, date, paid_to, total_amount, petty_cash_account_id, status) VALUES (%L, %L, %L, %L, 1, %L, %L)',
                     v_tenant, 'x', '2026-03-02', 'a', v_fund, 'draft'))),
    ('read-only cannot reverse', 'NOT_AUTHORIZED', _pc_try(format('SELECT reverse_pcv(%L)', v_v))),
    ('read-only cannot transfer', 'NOT_AUTHORIZED',
      _pc_try(format('SELECT post_pc_transfer(%L, %L, 10, %L)', v_fund, v_fund2, '2026-03-03'))),
    ('read-only cannot post import', 'NOT_AUTHORIZED',
      _pc_try(format('SELECT post_petty_cash_import_batch(%L)', gen_random_uuid()))),
    ('read-only can still read vouchers', 'true',
      ((SELECT count(*) FROM petty_cash_vouchers WHERE id = v_v) = 1)::text);
  RESET ROLE;
  UPDATE users SET role_id = v_admin_role WHERE id = v_user;

  -- ── reverse_pcr: plain top-up ────────────────────────────────────────────
  SET LOCAL role authenticated;
  PERFORM set_config('request.jwt.claims', v_jwt, true);
  v_open := get_petty_cash_balance(v_fund);
  INSERT INTO petty_cash_replenishments (tenant_id, replenishment_number, date, petty_cash_account_id, bank_account_id, amount, status)
  VALUES (v_tenant, 'PCR-FIX-1', '2026-03-04', v_fund, v_bank, 3000, 'draft') RETURNING id INTO v_rep;
  v_rep_je := post_pcr(v_rep);
  v_rev := reverse_pcr(v_rep, '2026-03-05', 'test');
  v_bal := get_petty_cash_balance(v_fund);
  INSERT INTO probe VALUES
    ('top-up reversal restores fund', v_open::text, v_bal::text),
    ('top-up original linked', v_rev::text, (SELECT reversed_by::text FROM journal_entries WHERE id = v_rep_je)),
    ('top-up marked reversed', 'reversed', (SELECT status FROM petty_cash_replenishments WHERE id = v_rep)),
    ('second top-up reversal refused', 'INVALID_STATE', _pc_try(format('SELECT reverse_pcr(%L)', v_rep)));

  -- ── reverse_pcr: imprest replenishment un-reimburses its vouchers ────────
  v_imp := post_imprest_replenishment(v_fund, v_bank, '2026-03-06', ARRAY[v_v], true);
  INSERT INTO probe VALUES
    ('voucher reimbursed', (v_imp->>'replenishment_id'), (SELECT replenishment_id::text FROM petty_cash_vouchers WHERE id = v_v));
  PERFORM reverse_pcr((v_imp->>'replenishment_id')::uuid, '2026-03-06');
  INSERT INTO probe VALUES
    ('imprest reversal un-reimburses voucher', NULL, (SELECT replenishment_id::text FROM petty_cash_vouchers WHERE id = v_v));

  -- ── reverse_pcr refuses to take the box below zero ───────────────────────
  INSERT INTO petty_cash_replenishments (tenant_id, replenishment_number, date, petty_cash_account_id, bank_account_id, amount, status)
  VALUES (v_tenant, 'PCR-FIX-2', '2026-03-07', v_fund2, v_bank, 2000, 'draft') RETURNING id INTO v_rep;
  PERFORM post_pcr(v_rep);
  v_tr := post_pc_transfer(v_fund2, v_fund, 1500, '2026-03-07', NULL);
  INSERT INTO probe VALUES
    ('reversal below zero refused', 'INSUFFICIENT_FUNDS', _pc_try(format('SELECT reverse_pcr(%L)', v_rep)));

  -- ── post_pc_transfer ─────────────────────────────────────────────────────
  v_bal2 := get_petty_cash_balance(v_fund2);
  INSERT INTO probe VALUES
    ('transfer moved cash', '500.00', v_bal2::text),
    ('transfer number', 'true',
      ((SELECT reference FROM journal_entries WHERE id = v_tr) ~ '^PCT-\d{4}-\d{4,}$')::text),
    ('transfer overdraw refused', 'INSUFFICIENT_FUNDS',
      _pc_try(format('SELECT post_pc_transfer(%L, %L, 99999, %L)', v_fund2, v_fund, '2026-03-08'))),
    ('transfer to self refused', 'SAME_FUND',
      _pc_try(format('SELECT post_pc_transfer(%L, %L, 1, %L)', v_fund, v_fund, '2026-03-08')));

  -- ── reverse_pc_count ─────────────────────────────────────────────────────
  v_bal := get_petty_cash_balance(v_fund);
  INSERT INTO petty_cash_counts (tenant_id, count_number, petty_cash_account_id, count_date, status, counted_by)
  VALUES (v_tenant, 'PCC-FIX-1', v_fund, '2026-03-20', 'draft', v_user) RETURNING id INTO v_cnt;
  INSERT INTO petty_cash_count_denominations (count_id, denomination, denom_type, quantity, subtotal, sort_order)
  VALUES (v_cnt, 1000, 'note', 1, 1000, 1);
  PERFORM post_pc_count(v_cnt);   -- shortage: counted 1,000 vs book
  PERFORM reverse_pc_count(v_cnt, '2026-03-21', 'miscounted');
  INSERT INTO probe VALUES
    ('count reversal restores fund', v_bal::text, get_petty_cash_balance(v_fund)::text),
    ('count marked reversed', 'reversed', (SELECT status FROM petty_cash_counts WHERE id = v_cnt)),
    ('count variance entry linked', 'true',
      ((SELECT reversed_by FROM journal_entries WHERE id = (SELECT journal_entry_id FROM petty_cash_counts WHERE id = v_cnt)) IS NOT NULL)::text),
    ('second count reversal refused', 'INVALID_STATE', _pc_try(format('SELECT reverse_pc_count(%L)', v_cnt)));

  -- ── post_pc_opening_float ────────────────────────────────────────────────
  v_bal2 := get_petty_cash_balance(v_fund2);
  v_ob := post_pc_opening_float(v_fund2, 1000, '2026-01-01', 'float predates system');
  INSERT INTO probe VALUES
    ('opening float added', (v_bal2 + 1000)::text, get_petty_cash_balance(v_fund2)::text),
    ('opening float credits OBE', v_obe::text,
      (SELECT account_id::text FROM journal_lines WHERE journal_entry_id = v_ob AND credit > 0)),
    ('second opening float refused', 'OPENING_EXISTS',
      _pc_try(format('SELECT post_pc_opening_float(%L, 1, %L)', v_fund2, '2026-01-01')));

  -- ── fund guard ───────────────────────────────────────────────────────────
  INSERT INTO probe VALUES
    ('relink fund with history refused', 'PC_LOCKED',
      _pc_try(format('UPDATE petty_cash_accounts SET account_id = %L WHERE id = %L', v_bank, v_fund))),
    ('delete fund with history refused', 'PC_LOCKED',
      _pc_try(format('DELETE FROM petty_cash_accounts WHERE id = %L', v_fund)));
  RESET ROLE;
END
$t$;

SELECT CASE WHEN expected IS NOT DISTINCT FROM actual THEN 'PASS' ELSE 'FAIL' END AS r,
       k, expected, actual
FROM probe
ORDER BY CASE WHEN expected IS NOT DISTINCT FROM actual THEN 1 ELSE 0 END, k;

ROLLBACK;
