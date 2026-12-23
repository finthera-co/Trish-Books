-- Petty cash voucher lifecycle + direct-write guard (migration 20261223100000).
-- Run: npx supabase db query --linked --file supabase/tests/petty_cash_voucher_lifecycle.sql
-- Everything rolls back. Every row of the final SELECT should read PASS.
--
-- Not covered here: the double-post race itself needs two sessions. post_pcv /
-- post_pcr / post_pc_count re-read the document FOR UPDATE after the fund lock,
-- and the unique-source backstop is probed below.

BEGIN;

CREATE TEMP TABLE probe (k TEXT, expected TEXT, actual TEXT) ON COMMIT DROP;
GRANT INSERT, SELECT ON probe TO authenticated;

-- Runs a statement as the current role; returns 'ok' or the error's code prefix.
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
  v_gl UUID; v_obe UUID; v_exp1 UUID; v_exp2 UUID; v_susp UUID;
  v_v1 UUID; v_v2 UUID; v_num1 TEXT; v_num2 TEXT;
  v_je UUID; v_rev UUID; v_open NUMERIC; v_bal NUMERIC;
  v_cnt UUID; v_batch UUID; v_post JSONB; v_revb JSONB; v_iv UUID; v_pre_batch NUMERIC;
BEGIN
  SELECT account_id INTO v_gl FROM petty_cash_accounts WHERE id = v_fund;
  SELECT id INTO v_obe  FROM accounts WHERE tenant_id = v_tenant AND account_code = '3900';
  SELECT id INTO v_exp1 FROM accounts WHERE tenant_id = v_tenant AND account_code = '6020';
  SELECT id INTO v_exp2 FROM accounts WHERE tenant_id = v_tenant AND account_code = '6030';

  -- Top the fund up to +20,000 whatever its current (test-tenant) balance is.
  SELECT 20000 - COALESCE(SUM(jl.debit - jl.credit), 0) INTO v_bal
  FROM journal_lines jl JOIN journal_entries je ON je.id = jl.journal_entry_id
  WHERE jl.account_id = v_gl AND je.status = 'posted';
  INSERT INTO journal_entries (id, tenant_id, entry_date, description, status, entry_type, is_system_generated, posted_at)
  VALUES ('33333333-3333-3333-3333-333333333333', v_tenant, '2026-01-01', 'fixture float', 'posted', 'manual', true, now());
  INSERT INTO journal_lines (journal_entry_id, tenant_id, account_id, debit, credit)
  VALUES ('33333333-3333-3333-3333-333333333333', v_tenant, v_gl, v_bal, 0),
         ('33333333-3333-3333-3333-333333333333', v_tenant, v_obe, 0, v_bal);

  SET LOCAL role authenticated;
  PERFORM set_config('request.jwt.claims', v_jwt, true);
  v_open := get_petty_cash_balance(v_fund);

  -- ── create: number comes from the shared serial, not the client ──────────
  INSERT INTO petty_cash_vouchers (tenant_id, voucher_number, date, paid_to, total_amount,
                                   petty_cash_account_id, prepared_by, status)
  VALUES (v_tenant, 'HAND-TYPED', '2026-03-01', 'Nimal', 500, v_fund, v_user, 'draft')
  RETURNING id, voucher_number INTO v_v1, v_num1;
  INSERT INTO petty_cash_voucher_lines (voucher_id, line_no, date, description, account_id, amount)
  VALUES (v_v1, 1, '2026-03-01', 'tea', v_exp1, 500);

  INSERT INTO probe VALUES ('number assigned by server', 'true', (v_num1 ~ '^PCV-2026-\d{4,}$')::text);

  INSERT INTO probe VALUES
    ('direct approve blocked', 'PC_LOCKED',
      _pc_try(format('UPDATE petty_cash_vouchers SET status=%L WHERE id=%L', 'approved', v_v1))),
    ('insert as approved blocked', 'PC_LOCKED',
      _pc_try(format('INSERT INTO petty_cash_vouchers (tenant_id, voucher_number, date, paid_to, total_amount, petty_cash_account_id, status) VALUES (%L, %L, %L, %L, 1, %L, %L)',
                     v_tenant, 'X', '2026-03-01', 'x', v_fund, 'approved'))),
    ('draft edit allowed', 'ok',
      _pc_try(format('UPDATE petty_cash_vouchers SET paid_to=%L WHERE id=%L', 'Nimal P', v_v1)));

  -- ── post ─────────────────────────────────────────────────────────────────
  v_je := post_pcv(v_v1);
  INSERT INTO probe VALUES
    ('post source key', 'petty_cash_voucher/' || v_v1,
      (SELECT source_type || '/' || source_id FROM journal_entries WHERE id = v_je)),
    ('second post refused', 'INVALID_STATE', _pc_try(format('SELECT post_pcv(%L)', v_v1))),
    ('edit posted total blocked', 'PC_LOCKED',
      _pc_try(format('UPDATE petty_cash_vouchers SET total_amount=1 WHERE id=%L', v_v1))),
    ('reject posted blocked', 'PC_LOCKED',
      _pc_try(format('UPDATE petty_cash_vouchers SET status=%L WHERE id=%L', 'rejected', v_v1))),
    ('delete posted voucher blocked', 'PC_LOCKED',
      _pc_try(format('DELETE FROM petty_cash_vouchers WHERE id=%L', v_v1))),
    ('edit posted line blocked', 'PC_LOCKED',
      _pc_try(format('UPDATE petty_cash_voucher_lines SET amount=1 WHERE voucher_id=%L', v_v1))),
    ('add line to posted blocked', 'PC_LOCKED',
      _pc_try(format('INSERT INTO petty_cash_voucher_lines (voucher_id, line_no, date, description, account_id, amount) VALUES (%L, 2, %L, %L, %L, 1)',
                     v_v1, '2026-03-01', 'x', v_exp1))),
    ('delete posted line blocked', 'PC_LOCKED',
      _pc_try(format('DELETE FROM petty_cash_voucher_lines WHERE voucher_id=%L', v_v1))),
    ('attach receipt to posted allowed', 'ok',
      _pc_try(format('UPDATE petty_cash_vouchers SET receipt_urls=ARRAY[%L] WHERE id=%L', 'x/y.pdf', v_v1)));
  RESET ROLE;

  -- unique-source backstop against any second live entry for the voucher
  INSERT INTO probe VALUES ('second live entry refused by index',
    'duplicate key value violates unique constraint "idx_je_unique_source"',
    _pc_try(format('INSERT INTO journal_entries (tenant_id, entry_date, description, status, entry_type, source_type, source_id) VALUES (%L, %L, %L, %L, %L, %L, %L)',
                   v_tenant, '2026-03-01', 'dup', 'posted', 'petty_cash', 'petty_cash_voucher', v_v1)));

  -- ── reverse ──────────────────────────────────────────────────────────────
  SET LOCAL role authenticated;
  PERFORM set_config('request.jwt.claims', v_jwt, true);
  v_rev := reverse_pcv(v_v1, '2026-03-05', 'test');
  v_bal := get_petty_cash_balance(v_fund);
  INSERT INTO probe VALUES
    ('second reversal refused', 'INVALID_STATE', _pc_try(format('SELECT reverse_pcv(%L)', v_v1)));
  RESET ROLE;

  INSERT INTO probe VALUES
    ('original linked to reversal', v_rev::text, (SELECT reversed_by::text FROM journal_entries WHERE id = v_je)),
    ('original still posted', 'posted', (SELECT status FROM journal_entries WHERE id = v_je)),
    ('reversal points back', v_je::text, (SELECT reversal_of::text FROM journal_entries WHERE id = v_rev)),
    ('reversal has author', v_user::text, (SELECT created_by::text FROM journal_entries WHERE id = v_rev)),
    ('voucher marked reversed', 'reversed', (SELECT status FROM petty_cash_vouchers WHERE id = v_v1)),
    ('fund balance restored', v_open::text, v_bal::text),
    ('audit row written', '1', (SELECT count(*)::text FROM audit_logs WHERE record_id = v_v1 AND action = 'Petty Cash Voucher Reversed'));
  INSERT INTO probe
  SELECT 'pair nets to zero per account', '0', count(*)::text FROM (
    SELECT jl.account_id FROM journal_lines jl WHERE jl.journal_entry_id IN (v_je, v_rev)
    GROUP BY jl.account_id HAVING sum(jl.debit - jl.credit) <> 0) x;

  -- ── reversal date before posting date ────────────────────────────────────
  SET LOCAL role authenticated;
  PERFORM set_config('request.jwt.claims', v_jwt, true);
  INSERT INTO petty_cash_vouchers (tenant_id, voucher_number, date, paid_to, total_amount,
                                   petty_cash_account_id, prepared_by, status)
  VALUES (v_tenant, 'HAND-TYPED', '2026-03-10', 'Sunil', 250, v_fund, v_user, 'pending')
  RETURNING id, voucher_number INTO v_v2, v_num2;
  INSERT INTO petty_cash_voucher_lines (voucher_id, line_no, date, description, account_id, amount)
  VALUES (v_v2, 1, '2026-03-10', 'fuel', v_exp2, 250);
  PERFORM post_pcv(v_v2);
  INSERT INTO probe VALUES
    ('numbers sequential', 'true',
      (split_part(v_num2, '-', 3)::int = split_part(v_num1, '-', 3)::int + 1)::text),
    ('reversal before posting date refused', 'INVALID_DATE',
      _pc_try(format('SELECT reverse_pcv(%L, %L)', v_v2, '2026-03-01')));

  -- ── replenishment + count ────────────────────────────────────────────────
  INSERT INTO probe VALUES
    ('insert posted replenishment blocked', 'PC_LOCKED',
      _pc_try(format('INSERT INTO petty_cash_replenishments (tenant_id, replenishment_number, date, petty_cash_account_id, bank_account_id, amount, status) VALUES (%L, %L, %L, %L, %L, 10, %L)',
                     v_tenant, 'PCR-T', '2026-03-01', v_fund, v_obe, 'approved')));

  INSERT INTO petty_cash_counts (tenant_id, count_number, petty_cash_account_id, count_date, status, counted_by)
  VALUES (v_tenant, 'PCC-TEST-1', v_fund, '2026-03-20', 'draft', v_user)
  RETURNING id INTO v_cnt;
  INSERT INTO petty_cash_count_denominations (count_id, denomination, denom_type, quantity, subtotal, sort_order)
  VALUES (v_cnt, 5000, 'note', 1, 5000, 1);
  PERFORM post_pc_count(v_cnt);
  INSERT INTO probe VALUES
    ('count posted', 'posted', (SELECT status FROM petty_cash_counts WHERE id = v_cnt)),
    ('edit posted count blocked', 'PC_LOCKED',
      _pc_try(format('UPDATE petty_cash_counts SET notes=%L WHERE id=%L', 'x', v_cnt))),
    ('add denomination to posted count blocked', 'PC_LOCKED',
      _pc_try(format('INSERT INTO petty_cash_count_denominations (count_id, denomination, denom_type, quantity, subtotal, sort_order) VALUES (%L, 100, %L, 1, 100, 2)',
                     v_cnt, 'note'))),
    ('second count post refused', 'INVALID_STATE', _pc_try(format('SELECT post_pc_count(%L)', v_cnt)));
  RESET ROLE;

  -- ── import revert skips a voucher already reversed on its own ────────────
  INSERT INTO accounts (tenant_id, account_code, account_name, account_type, is_postable, is_active)
  VALUES (v_tenant, '1291', 'Suspense Account T', 'Asset', true, true) RETURNING id INTO v_susp;
  INSERT INTO account_settings (tenant_id, suspense_account_id) VALUES (v_tenant, v_susp)
  ON CONFLICT (tenant_id) DO UPDATE SET suspense_account_id = EXCLUDED.suspense_account_id;

  INSERT INTO petty_cash_import_batches
    (tenant_id, petty_cash_account_id, file_name, file_hash, date_format, amount_orientation, row_count, imported_by)
  VALUES (v_tenant, v_fund, 'lifecycle.xlsx', 'lifecycle-hash-001', 'DD/MM/YYYY', 'contra', 2, v_user)
  RETURNING id INTO v_batch;
  INSERT INTO petty_cash_import_lines
    (batch_id, tenant_id, row_no, raw_date, raw_voucher_no, raw_name, raw_description, raw_account_type, raw_debit, raw_credit, parsed_date)
  VALUES
    (v_batch, v_tenant, 1, '01/04/2026', 'PV-901', 'Kamal', 'stationery', '6020', '300', '', '2026-04-01'),
    (v_batch, v_tenant, 2, '02/04/2026', 'PV-902', 'Ruwan', 'transport',  '6030', '700', '', '2026-04-02');

  SET LOCAL role authenticated;
  PERFORM set_config('request.jwt.claims', v_jwt, true);
  v_pre_batch := get_petty_cash_balance(v_fund);
  PERFORM resolve_petty_cash_import_lines(v_batch);
  v_post := post_petty_cash_import_batch(v_batch);
  SELECT voucher_id INTO v_iv FROM petty_cash_import_lines WHERE batch_id = v_batch AND row_no = 1;
  PERFORM reverse_pcv(v_iv, '2026-04-05', 'single voucher');
  v_revb := revert_petty_cash_import_batch(v_batch, 'whole file');
  v_bal := get_petty_cash_balance(v_fund);
  RESET ROLE;

  INSERT INTO probe VALUES
    ('import posted 2 vouchers', '2', v_post->>'vouchers_created'),
    ('revert skips reversed entry', '1', v_revb->>'entries_reversed'),
    ('balance back to pre-import', v_pre_batch::text, v_bal::text);
  INSERT INTO probe
  SELECT 'no entry reversed twice', '0', count(*)::text FROM (
    SELECT reversal_of FROM journal_entries
    WHERE reversal_of IN (SELECT journal_entry_id FROM petty_cash_import_lines WHERE batch_id = v_batch)
      AND status = 'posted'
    GROUP BY reversal_of HAVING count(*) > 1) x;
  INSERT INTO probe
  SELECT 'batch originals all linked', '0', count(*)::text
  FROM journal_entries
  WHERE id IN (SELECT journal_entry_id FROM petty_cash_import_lines WHERE batch_id = v_batch)
    AND reversed_by IS NULL;
END
$t$;

SELECT CASE WHEN expected IS NOT DISTINCT FROM actual THEN 'PASS' ELSE 'FAIL' END AS r,
       k, expected, actual
FROM probe
ORDER BY CASE WHEN expected IS NOT DISTINCT FROM actual THEN 1 ELSE 0 END, k;

ROLLBACK;
