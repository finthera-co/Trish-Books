-- ═══════════════════════════════════════════════════════════════════════════
-- Reversal model: data fix for entries that were voided AND reversed.
--
-- Before 20261206190000_reversal_model, invoice void / unpost (post-invoice)
-- marked the original entry 'voided' and also posted a mirrored reversal. Reports
-- skip voided entries, so each document was undone twice. As of 2026-12-06 there
-- were 13 such pairs, all invoice -> invoice_reversal, in 3 tenants; none in a
-- closed period or a bank reconciliation. 11 come from unpost + re-post (the GL
-- showed new total minus old total), 2 from voided invoices (the GL showed the
-- invoice negative).
--
-- Fix per pair: restore the original to posted (counted again) and link it to its
-- reversal via reversed_by, in the same UPDATE so idx_je_unique_source (which
-- ignores reversed originals) never sees two live entries for one invoice. Same
-- side effects as unvoid_journal_entry: monthly budget consumption recalculated
-- for the entry's P&L accounts, and one audit_logs row per restored entry.
-- Idempotent: only originals still 'voided' with a posted reversal are touched.
-- Also covers void_check pairs (reversal linked only via payment_vouchers).
-- ═══════════════════════════════════════════════════════════════════════════

DO $$
DECLARE
  p   record;
  r   uuid;
  v_n integer := 0;
BEGIN
  FOR p IN
    SELECT o.id AS orig, rv.id AS rev, o.tenant_id, o.entry_date, o.reference, o.void_reason, o.voided_at, o.voided_by
    FROM public.journal_entries o
    JOIN LATERAL (
      SELECT r2.id FROM public.journal_entries r2
      WHERE r2.reversal_of = o.id AND r2.status = 'posted'
      ORDER BY r2.created_at LIMIT 1
    ) rv ON true
    WHERE o.status = 'voided'
    UNION
    SELECT o.id, rj.id, o.tenant_id, o.entry_date, o.reference, o.void_reason, o.voided_at, o.voided_by
    FROM public.payment_vouchers pv
    JOIN public.journal_entries o  ON o.id = pv.journal_entry_id AND o.status = 'voided'
    JOIN public.journal_entries rj ON rj.id = pv.reversal_journal_entry_id AND rj.status = 'posted'
  LOOP
    UPDATE public.journal_entries
       SET status = 'posted', voided_at = NULL, voided_by = NULL, void_reason = NULL,
           reversed_by = p.rev
     WHERE id = p.orig AND status = 'voided';

    FOR r IN
      SELECT DISTINCT jl.account_id
      FROM public.journal_lines jl
      JOIN public.accounts a ON a.id = jl.account_id
      WHERE jl.journal_entry_id = p.orig
        AND a.account_type IN ('Expense', 'Cost of Goods Sold', 'Other Expense', 'Income', 'Other Income')
    LOOP
      PERFORM public.recalc_budget_consumption(
        p.tenant_id, r, public.derive_period(p.entry_date, 'monthly'), 'monthly', NULL, NULL, NULL);
    END LOOP;

    INSERT INTO public.audit_logs (action, table_name, record_id, user_id, tenant_id, details)
    VALUES ('Journal Restored (reversal model fix)', 'journal_entries', p.orig, NULL, p.tenant_id,
            jsonb_build_object('reversed_by', p.rev, 'reference', p.reference, 'entry_date', p.entry_date,
                               'previous_void_reason', p.void_reason, 'previously_voided_at', p.voided_at,
                               'previously_voided_by', p.voided_by,
                               'why', 'Entry was voided AND reversed, so reports undid it twice. Restored and linked to its reversal.'));
    v_n := v_n + 1;
  END LOOP;

  RAISE NOTICE 'reversal model data fix: % entries restored', v_n;
END $$;
