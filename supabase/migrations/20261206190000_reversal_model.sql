-- ═══════════════════════════════════════════════════════════════════════════
-- Reversal model: undo a posted document with a reversal, never void + reversal.
--
-- Reports count journal_entries with status = 'posted' AND voided_at IS NULL.
-- Several undo flows marked the original 'voided' AND posted a mirrored
-- reversal, so reports dropped the original and still counted the reversal: the
-- document's effect was reversed twice (a voided 1,000 receipt left the bank at
-- -1,000). From here on the original stays posted (counted) and is linked to
-- its reversal by reversed_by; the pair nets to zero and past periods are not
-- rewritten. A plain void (no reversal) remains valid for manual entries only.
--
-- idx_je_unique_source allowed one live entry per (source_type, source_id) and
-- relied on the void to let an unposted invoice be re-posted. It now also
-- excludes reversed originals (reversed_by IS NOT NULL).
-- ═══════════════════════════════════════════════════════════════════════════

ALTER TABLE public.journal_entries
  ADD COLUMN IF NOT EXISTS reversed_by uuid REFERENCES public.journal_entries(id) ON DELETE SET NULL;
COMMENT ON COLUMN public.journal_entries.reversed_by IS
  'Set on an original entry when a reversal is posted for it. The original stays posted and counted; the pair nets to zero.';

-- ~35k rows: a plain rebuild inside the migration transaction is quick.
DROP INDEX IF EXISTS public.idx_je_unique_source;
CREATE UNIQUE INDEX idx_je_unique_source ON public.journal_entries USING btree (source_type, source_id)
  WHERE source_type IS NOT NULL AND source_id IS NOT NULL
    AND status <> 'voided' AND source_type <> 'invoice_reversal'
    AND reversed_by IS NULL;

-- ── void_supplier_bill: mark reversed instead of voiding ──
CREATE OR REPLACE FUNCTION public.void_supplier_bill(p_bill_id uuid, p_reason text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_tenant uuid;
  v_user uuid;
  v_bill supplier_bills%ROWTYPE;
  v_rev_je uuid;
  v_l RECORD;
BEGIN
  SELECT id, tenant_id INTO v_user, v_tenant FROM public.users WHERE auth_user_id = auth.uid() LIMIT 1;
  IF v_tenant IS NULL THEN RAISE EXCEPTION 'Not authenticated'; END IF;

  SELECT * INTO v_bill FROM public.supplier_bills WHERE id = p_bill_id AND tenant_id = v_tenant FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Bill not found'; END IF;
  IF v_bill.status = 'voided' THEN RAISE EXCEPTION 'Bill is already voided'; END IF;
  IF v_bill.status NOT IN ('posted','paid') THEN RAISE EXCEPTION 'Only posted or paid bills can be voided (bill is %)', v_bill.status; END IF;
  IF v_bill.amount_paid > 0.005 THEN
    RAISE EXCEPTION 'This bill has payments applied — void the bill payment(s) first, then void the bill';
  END IF;
  IF public.is_period_closed(v_tenant, CURRENT_DATE) THEN
    RAISE EXCEPTION 'Accounting period for % is closed.', CURRENT_DATE;
  END IF;

  IF v_bill.journal_entry_id IS NOT NULL THEN
    INSERT INTO public.journal_entries (
      tenant_id, entry_date, description, reference, status, posted_at,
      created_by, source_type, source_id, is_system_generated, entry_type, reversal_of
    ) VALUES (
      v_tenant, CURRENT_DATE, 'Void: Bill ' || v_bill.bill_number || COALESCE(' — ' || p_reason, ''),
      v_bill.bill_number, 'posted', now(), v_user, 'bill_void', v_bill.id, true, 'bill_void', v_bill.journal_entry_id
    )
    RETURNING id INTO v_rev_je;

    FOR v_l IN SELECT account_id, debit, credit FROM public.journal_lines WHERE journal_entry_id = v_bill.journal_entry_id LOOP
      INSERT INTO public.journal_lines (journal_entry_id, account_id, debit, credit)
      VALUES (v_rev_je, v_l.account_id, v_l.credit, v_l.debit);
    END LOOP;

    -- Reversal model: the original stays posted and is linked to its reversal.
    UPDATE public.journal_entries SET reversed_by = v_rev_je WHERE id = v_bill.journal_entry_id;

    PERFORM public.reverse_tax_transactions(v_tenant, 'supplier_bill', v_bill.id, v_rev_je, CURRENT_DATE);
  END IF;

  UPDATE public.supplier_bills
  SET status = 'voided', voided_at = now(), voided_by = v_user, void_reason = p_reason,
      reversal_journal_entry_id = v_rev_je
  WHERE id = p_bill_id;

  RETURN jsonb_build_object('ok', true, 'reversal_journal_id', v_rev_je);
END;
$function$;

-- ── void_bill_payment: mark reversed instead of voiding ──
CREATE OR REPLACE FUNCTION public.void_bill_payment(p_payment_id uuid, p_reason text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_tenant uuid;
  v_user uuid;
  v_pmt bill_payments%ROWTYPE;
  v_rev_je uuid;
  v_l RECORD;
  v_bill_ids uuid[];
BEGIN
  SELECT id, tenant_id INTO v_user, v_tenant FROM public.users WHERE auth_user_id = auth.uid() LIMIT 1;
  IF v_tenant IS NULL THEN RAISE EXCEPTION 'Not authenticated'; END IF;

  SELECT * INTO v_pmt FROM public.bill_payments WHERE id = p_payment_id AND tenant_id = v_tenant FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Payment not found'; END IF;
  IF v_pmt.status = 'voided' THEN RAISE EXCEPTION 'Payment is already voided'; END IF;
  IF public.is_period_closed(v_tenant, CURRENT_DATE) THEN
    RAISE EXCEPTION 'Accounting period for % is closed.', CURRENT_DATE;
  END IF;

  SELECT array_agg(DISTINCT bill_id) INTO v_bill_ids
  FROM public.bill_payment_allocations WHERE payment_id = p_payment_id;

  IF v_pmt.journal_entry_id IS NOT NULL THEN
    INSERT INTO public.journal_entries (
      tenant_id, entry_date, description, reference, status, posted_at,
      created_by, source_type, source_id, is_system_generated, entry_type, reversal_of
    ) VALUES (
      v_tenant, CURRENT_DATE, 'Void: Bill payment' || COALESCE(' ' || v_pmt.reference, '') || COALESCE(' — ' || p_reason, ''),
      v_pmt.reference, 'posted', now(), v_user, 'bill_payment_void', v_pmt.id, true, 'bill_payment_void', v_pmt.journal_entry_id
    )
    RETURNING id INTO v_rev_je;

    FOR v_l IN SELECT account_id, debit, credit FROM public.journal_lines WHERE journal_entry_id = v_pmt.journal_entry_id LOOP
      INSERT INTO public.journal_lines (journal_entry_id, account_id, debit, credit)
      VALUES (v_rev_je, v_l.account_id, v_l.credit, v_l.debit);
    END LOOP;

    -- Reversal model: the original stays posted and is linked to its reversal.
    UPDATE public.journal_entries SET reversed_by = v_rev_je WHERE id = v_pmt.journal_entry_id;

    IF v_pmt.wht_amount > 0 THEN
      PERFORM public.reverse_tax_transactions(v_tenant, 'bill_payment', v_pmt.id, v_rev_je, CURRENT_DATE);
    END IF;
  END IF;

  -- fn_update_bill_amount_paid fires per deleted row and recomputes each
  -- bill's amount_paid from the rows that remain.
  DELETE FROM public.bill_payment_allocations WHERE payment_id = p_payment_id;

  UPDATE public.supplier_bills b
  SET status = 'posted'
  WHERE b.id = ANY(v_bill_ids) AND b.status = 'paid' AND b.amount_paid < b.total_amount - 0.005;

  UPDATE public.bill_payments
  SET status = 'voided', voided_at = now(), voided_by = v_user, void_reason = p_reason,
      reversal_journal_entry_id = v_rev_je
  WHERE id = p_payment_id;

  RETURN jsonb_build_object('ok', true, 'reversal_journal_id', v_rev_je, 'bills_restored', COALESCE(array_length(v_bill_ids, 1), 0));
END;
$function$;

-- ── void_vendor_refund: mark reversed instead of voiding ──
CREATE OR REPLACE FUNCTION public.void_vendor_refund(p_refund_id uuid, p_reason text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_tenant uuid;
  v_user uuid;
  v_ref vendor_refunds%ROWTYPE;
  v_rev_je uuid;
  v_l RECORD;
BEGIN
  SELECT id, tenant_id INTO v_user, v_tenant FROM public.users WHERE auth_user_id = auth.uid() LIMIT 1;
  IF v_tenant IS NULL THEN RAISE EXCEPTION 'Not authenticated'; END IF;

  SELECT * INTO v_ref FROM public.vendor_refunds WHERE id = p_refund_id AND tenant_id = v_tenant FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Refund not found'; END IF;
  IF v_ref.status = 'voided' THEN RAISE EXCEPTION 'Refund is already voided'; END IF;
  IF public.is_period_closed(v_tenant, CURRENT_DATE) THEN
    RAISE EXCEPTION 'Accounting period for % is closed.', CURRENT_DATE;
  END IF;

  IF v_ref.journal_entry_id IS NOT NULL THEN
    INSERT INTO public.journal_entries (
      tenant_id, entry_date, description, reference, status, posted_at,
      created_by, source_type, source_id, is_system_generated, entry_type, reversal_of
    ) VALUES (
      v_tenant, CURRENT_DATE, 'Void: Vendor refund' || COALESCE(' — ' || p_reason, ''),
      v_ref.reference, 'posted', now(), v_user, 'vendor_refund_void', v_ref.id, true, 'vendor_refund_void', v_ref.journal_entry_id
    )
    RETURNING id INTO v_rev_je;

    FOR v_l IN SELECT account_id, debit, credit FROM public.journal_lines WHERE journal_entry_id = v_ref.journal_entry_id LOOP
      INSERT INTO public.journal_lines (journal_entry_id, account_id, debit, credit)
      VALUES (v_rev_je, v_l.account_id, v_l.credit, v_l.debit);
    END LOOP;

    -- Reversal model: the original stays posted and is linked to its reversal.
    UPDATE public.journal_entries SET reversed_by = v_rev_je WHERE id = v_ref.journal_entry_id;
  END IF;

  UPDATE public.vendor_refunds
  SET status = 'voided', voided_at = now(), voided_by = v_user, void_reason = p_reason,
      reversal_journal_entry_id = v_rev_je
  WHERE id = p_refund_id;

  RETURN jsonb_build_object('ok', true, 'reversal_journal_id', v_rev_je);
END;
$function$;

-- ── void_tax_remittance: mark reversed instead of voiding ──
CREATE OR REPLACE FUNCTION public.void_tax_remittance(p_remittance_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_tenant uuid; v_user uuid; v_role text;
  v_rem tax_remittances%ROWTYPE;
  v_rev_je uuid;
  v_l RECORD;
BEGIN
  SELECT u.id, u.tenant_id, r.role_name INTO v_user, v_tenant, v_role
  FROM public.users u LEFT JOIN public.roles r ON r.id=u.role_id
  WHERE u.auth_user_id=auth.uid() LIMIT 1;
  IF v_tenant IS NULL THEN RAISE EXCEPTION 'Not authenticated'; END IF;
  IF v_role NOT IN ('Primary Admin','Company Admin','Super Admin') THEN
    RAISE EXCEPTION 'Voiding a tax remittance requires a tenant admin role';
  END IF;

  SELECT * INTO v_rem FROM public.tax_remittances WHERE id=p_remittance_id AND tenant_id=v_tenant FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Remittance not found'; END IF;
  IF v_rem.status<>'posted' THEN RAISE EXCEPTION 'Only posted remittances can be voided'; END IF;

  INSERT INTO public.journal_entries(tenant_id, entry_date, description, reference, status, posted_at,
    created_by, source_type, source_id, is_system_generated, entry_type, reversal_of)
  VALUES (v_tenant, CURRENT_DATE, 'Reversal of tax remittance '||v_rem.id, v_rem.reference,
    'posted', now(), v_user, 'tax_remittance_reversal', v_rem.id, true, 'tax_remittance', v_rem.journal_entry_id)
  RETURNING id INTO v_rev_je;

  FOR v_l IN SELECT account_id, debit, credit FROM public.journal_lines WHERE journal_entry_id=v_rem.journal_entry_id LOOP
    INSERT INTO public.journal_lines(journal_entry_id, account_id, debit, credit)
    VALUES (v_rev_je, v_l.account_id, v_l.credit, v_l.debit);
  END LOOP;

  PERFORM public.reverse_tax_transactions(v_tenant, 'tax_remittance', v_rem.id, v_rev_je, CURRENT_DATE);

  -- Reversal model: the original stays posted and is linked to its reversal.
  UPDATE public.journal_entries SET reversed_by = v_rev_je WHERE id = v_rem.journal_entry_id;
  UPDATE public.tax_remittances SET status='voided' WHERE id=p_remittance_id;

  RETURN jsonb_build_object('ok',true,'reversal_journal_id',v_rev_je);
END $function$;

-- ── rpc_void_payroll_run: mark reversed instead of voiding ──
CREATE OR REPLACE FUNCTION public.rpc_void_payroll_run(p_run_id uuid, p_reason text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_tenant uuid; v_user uuid; v_role text;
  v_run RECORD; v_rev_je uuid; v_l RECORD; v_rep RECORD; v_loans int := 0;
BEGIN
  SELECT u.id, u.tenant_id INTO v_user, v_tenant FROM public.users u WHERE u.auth_user_id = auth.uid() LIMIT 1;
  IF v_tenant IS NULL THEN RAISE EXCEPTION 'Not authenticated'; END IF;
  v_role := public.get_user_role_name();
  IF v_role NOT IN ('Primary Admin','Company Admin','Super Admin') THEN
    RAISE EXCEPTION 'Voiding a payroll run requires a tenant admin role';
  END IF;

  SELECT * INTO v_run FROM public.payroll_runs WHERE id = p_run_id AND tenant_id = v_tenant FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Payroll run not found'; END IF;
  IF v_run.status = 'voided' THEN RAISE EXCEPTION 'Run is already voided'; END IF;
  IF v_run.status = 'finalized' THEN RAISE EXCEPTION 'Finalized runs are immutable — cannot void'; END IF;

  -- 1. Reverse the GL journal entry (swap debit/credit); the original stays posted, marked reversed.
  IF v_run.journal_entry_id IS NOT NULL THEN
    INSERT INTO public.journal_entries (tenant_id, entry_date, description, reference, status, posted_at,
      created_by, source_type, source_id, is_system_generated, reversal_of)
    VALUES (v_tenant, CURRENT_DATE, 'Reversal of payroll ' || COALESCE(v_run.run_number,''), v_run.run_number,
      'posted', now(), v_user, 'payroll_void', v_run.id, true, v_run.journal_entry_id)
    RETURNING id INTO v_rev_je;

    FOR v_l IN SELECT account_id, debit, credit FROM public.journal_lines WHERE journal_entry_id = v_run.journal_entry_id LOOP
      INSERT INTO public.journal_lines (journal_entry_id, account_id, debit, credit)
      VALUES (v_rev_je, v_l.account_id, v_l.credit, v_l.debit);
    END LOOP;

    -- Reversal model: the original stays posted and is linked to its reversal.
    UPDATE public.journal_entries SET reversed_by = v_rev_je WHERE id = v_run.journal_entry_id;
  END IF;

  -- 2. Restore loan balances and remove this run's repayments.
  FOR v_rep IN SELECT * FROM public.loan_repayments WHERE payroll_run_id = p_run_id LOOP
    UPDATE public.employee_loans
      SET balance = balance + v_rep.amount, status = 'active'
      WHERE id = v_rep.loan_id;
    v_loans := v_loans + 1;
  END LOOP;
  DELETE FROM public.loan_repayments WHERE payroll_run_id = p_run_id;

  -- 3. Mark the run voided.
  UPDATE public.payroll_runs
    SET status = 'voided', notes = COALESCE(notes,'') ||
        CASE WHEN p_reason IS NOT NULL THEN ' [voided: ' || p_reason || ']' ELSE ' [voided]' END
    WHERE id = p_run_id;

  RETURN jsonb_build_object('ok', true, 'reversal_journal_id', v_rev_je, 'loans_restored', v_loans);
END; $function$;

-- ── void_check: link the reversal (reversal_of) and mark reversed instead of voiding ──
CREATE OR REPLACE FUNCTION public.void_check(p_voucher_id uuid, p_reason text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_tenant_id  uuid;
  v_user_id    uuid;
  v_voucher    payment_vouchers%ROWTYPE;
  v_reversal_id uuid;
BEGIN
  SELECT id, tenant_id INTO v_user_id, v_tenant_id
  FROM users WHERE auth_user_id = auth.uid() LIMIT 1;

  IF v_tenant_id IS NULL THEN
    RAISE EXCEPTION 'Not authenticated';
  END IF;

  SELECT * INTO v_voucher FROM payment_vouchers
  WHERE id = p_voucher_id AND tenant_id = v_tenant_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Check not found in this tenant';
  END IF;

  IF v_voucher.status = 'voided' THEN
    RAISE EXCEPTION 'Check is already voided';
  END IF;

  IF v_voucher.status <> 'posted' THEN
    RAISE EXCEPTION 'Only a posted check can be voided (status is "%")', v_voucher.status;
  END IF;

  IF public.is_period_closed(v_tenant_id, CURRENT_DATE) THEN
    RAISE EXCEPTION 'Cannot void a check — the current fiscal period is closed';
  END IF;

  IF v_voucher.journal_entry_id IS NULL THEN
    RAISE EXCEPTION 'Check has no linked journal entry to reverse';
  END IF;

  INSERT INTO journal_entries (tenant_id, description, entry_date, reference, created_by, status, posted_at, reversal_of, is_system_generated)
  VALUES (
    v_tenant_id,
    'Void: Check ' || COALESCE(v_voucher.cheque_number, v_voucher.voucher_number) || ' — ' || v_voucher.voucher_number,
    CURRENT_DATE,
    v_voucher.voucher_number || '-VOID',
    v_user_id,
    'posted',
    now(),
    v_voucher.journal_entry_id,
    true
  )
  RETURNING id INTO v_reversal_id;

  INSERT INTO journal_lines (journal_entry_id, account_id, debit, credit, cost_center_id)
  SELECT v_reversal_id, jl.account_id, jl.credit, jl.debit, jl.cost_center_id
  FROM journal_lines jl
  WHERE jl.journal_entry_id = v_voucher.journal_entry_id;

  -- Reversal model: the original stays posted and is linked to its reversal.
  UPDATE journal_entries SET reversed_by = v_reversal_id WHERE id = v_voucher.journal_entry_id;

  UPDATE payment_vouchers
  SET status = 'voided',
      voided_at = now(),
      voided_by = v_user_id,
      void_reason = NULLIF(p_reason, ''),
      reversal_journal_entry_id = v_reversal_id
  WHERE id = p_voucher_id;

  INSERT INTO audit_logs (tenant_id, user_id, action, table_name, record_id, details)
  VALUES (
    v_tenant_id, v_user_id, 'Check Voided', 'payment_vouchers', p_voucher_id,
    jsonb_build_object('reason', p_reason, 'reversal_journal_entry_id', v_reversal_id)
  );

  RETURN jsonb_build_object('voucher_id', p_voucher_id, 'reversal_journal_entry_id', v_reversal_id);
END;
$function$;
