-- ═══════════════════════════════════════════════════════════════════════════
-- journal_entry_reconciled_in(je) → statement_ending_date of the completed bank
-- reconciliation that clears one of the entry's lines, or NULL.
--
-- Pre-check for edge functions that void an entry and post a reversal
-- (post-invoice void/unpost, post-credit-note void, post-payment-received void).
-- trg_guard_reconciled_journal_entry refuses such voids anyway; this lets the
-- caller say so before writing anything, with a readable message.
-- ═══════════════════════════════════════════════════════════════════════════

CREATE OR REPLACE FUNCTION public.journal_entry_reconciled_in(p_journal_entry_id uuid)
RETURNS date
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_tenant uuid;
  v_date   date;
BEGIN
  SELECT je.tenant_id INTO v_tenant FROM public.journal_entries je WHERE je.id = p_journal_entry_id;
  IF v_tenant IS NULL THEN
    RETURN NULL;
  END IF;
  PERFORM public.assert_tenant_access(v_tenant);

  SELECT br.statement_ending_date INTO v_date
  FROM public.journal_lines jl
  JOIN public.reconciliation_transactions rt ON rt.journal_line_id = jl.id AND rt.cleared
  JOIN public.bank_reconciliations br ON br.id = rt.reconciliation_id AND br.status = 'reconciled'
  WHERE jl.journal_entry_id = p_journal_entry_id
  ORDER BY br.statement_ending_date DESC
  LIMIT 1;

  RETURN v_date;
END;
$$;

REVOKE ALL ON FUNCTION public.journal_entry_reconciled_in(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.journal_entry_reconciled_in(uuid) TO authenticated, service_role;
