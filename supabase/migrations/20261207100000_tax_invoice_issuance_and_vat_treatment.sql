-- Statutory VAT tax invoice (IRD Gazette 2481/22, effective 1 Oct 2026 per 2500/106).
--
-- 1. tax_codes.vat_treatment — standard / zero_rated / exempt. §4.2 lets only
--    supplies subject to VAT onto a tax invoice; VAT-EX and VAT0 are both VAT at
--    0% and were distinguishable only by their code string.
-- 2. invoices.tax_invoice_issued_at/_by/_copy_count + issue_tax_invoice() — the
--    record that a tax invoice went out, and the copy counter for re-downloads.
-- 3. Lock: once issued, the invoice and its lines can't be changed, reopened,
--    voided or deleted. Corrections go through a VAT credit note.

-- ── 1. vat_treatment ─────────────────────────────────────────────────────
ALTER TABLE public.tax_codes
  ADD COLUMN IF NOT EXISTS vat_treatment text
  CHECK (vat_treatment IN ('standard', 'zero_rated', 'exempt'));

COMMENT ON COLUMN public.tax_codes.vat_treatment IS
  'Output VAT codes only: standard | zero_rated | exempt. Exempt supplies may not appear on a tax invoice (Gazette 2481/22 §4.2). NULL for non-VAT and non-output codes.';

CREATE OR REPLACE FUNCTION public.tax_codes_default_vat_treatment()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF NEW.tax_type = 'VAT' AND NEW.collection_mode = 'output' THEN
    IF NEW.vat_treatment IS NULL THEN
      NEW.vat_treatment := CASE
        WHEN NEW.code = 'VAT-EX' OR NEW.name ILIKE '%exempt%' THEN 'exempt'
        WHEN NEW.code = 'VAT0' OR NEW.name ILIKE '%zero%rated%' THEN 'zero_rated'
        ELSE 'standard'
      END;
    END IF;
  ELSE
    NEW.vat_treatment := NULL;
  END IF;
  RETURN NEW;
END $$;

DROP TRIGGER IF EXISTS trg_tax_codes_vat_treatment ON public.tax_codes;
CREATE TRIGGER trg_tax_codes_vat_treatment
  BEFORE INSERT OR UPDATE OF code, name, tax_type, collection_mode, vat_treatment ON public.tax_codes
  FOR EACH ROW EXECUTE FUNCTION public.tax_codes_default_vat_treatment();

-- Backfill through the trigger's own rule (one place decides).
UPDATE public.tax_codes SET vat_treatment = NULL
WHERE tax_type = 'VAT' AND collection_mode = 'output' AND vat_treatment IS NULL;

-- ── 2. Issuance record ───────────────────────────────────────────────────
ALTER TABLE public.invoices
  ADD COLUMN IF NOT EXISTS tax_invoice_issued_at timestamptz,
  ADD COLUMN IF NOT EXISTS tax_invoice_issued_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS tax_invoice_copy_count integer NOT NULL DEFAULT 0;

COMMENT ON COLUMN public.invoices.tax_invoice_issued_at IS
  'When the statutory tax invoice was first issued (downloaded). Set once by issue_tax_invoice(); locks the invoice.';

CREATE OR REPLACE FUNCTION public.issue_tax_invoice(p_invoice_id uuid)
RETURNS TABLE (is_copy boolean, copy_no integer, issued_at timestamptz)
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
  v_inv  record;
  v_user uuid;
  v_reg  boolean;
  v_at   timestamptz;
  v_n    integer;
BEGIN
  SELECT i.id, i.tenant_id, i.status, i.invoice_number,
         i.tax_invoice_issued_at AS issued, i.tax_invoice_copy_count AS copies
    INTO v_inv
    FROM public.invoices i
   WHERE i.id = p_invoice_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Invoice not found' USING ERRCODE = 'P0002';
  END IF;

  PERFORM public.assert_tenant_access(v_inv.tenant_id);

  SELECT u.id INTO v_user FROM public.users u WHERE u.auth_user_id = auth.uid();
  IF v_user IS NULL THEN
    RAISE EXCEPTION 'No user record for the caller' USING ERRCODE = '42501';
  END IF;

  IF v_inv.status IN ('draft', 'voided') THEN
    RAISE EXCEPTION 'Invoice % is %; a tax invoice cannot be issued for it.', v_inv.invoice_number, v_inv.status
      USING ERRCODE = 'P0001';
  END IF;

  SELECT p.is_vat_registered INTO v_reg
    FROM public.tenant_tax_profiles p WHERE p.tenant_id = v_inv.tenant_id;
  IF NOT coalesce(v_reg, false) THEN
    RAISE EXCEPTION 'Only a VAT-registered company may issue a tax invoice.' USING ERRCODE = 'P0001';
  END IF;

  IF v_inv.issued IS NULL THEN
    v_at := now();
    UPDATE public.invoices
       SET tax_invoice_issued_at = v_at, tax_invoice_issued_by = v_user
     WHERE id = p_invoice_id;
    v_n := 0;
  ELSE
    v_at := v_inv.issued;
    v_n := v_inv.copies + 1;
    UPDATE public.invoices SET tax_invoice_copy_count = v_n WHERE id = p_invoice_id;
  END IF;

  INSERT INTO public.audit_logs (action, table_name, record_id, user_id, tenant_id, details)
  VALUES (
    CASE WHEN v_n = 0 THEN 'Tax Invoice Issued' ELSE 'Tax Invoice Copy Issued' END,
    'invoices', p_invoice_id, v_user, v_inv.tenant_id,
    jsonb_build_object('invoice_number', v_inv.invoice_number, 'copy_no', v_n, 'original_issued_at', v_at)
  );

  RETURN QUERY SELECT (v_n > 0), v_n, v_at;
END $$;

REVOKE ALL ON FUNCTION public.issue_tax_invoice(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.issue_tax_invoice(uuid) TO authenticated;

-- ── 3. Lock ──────────────────────────────────────────────────────────────
-- A tenant purge may set `finthera.purge_tenant = on` (transaction-local) to
-- delete issued invoices. Nothing else bypasses the lock.
CREATE OR REPLACE FUNCTION public.guard_issued_tax_invoice()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF OLD.tax_invoice_issued_at IS NOT NULL
       AND coalesce(current_setting('finthera.purge_tenant', true), '') <> 'on' THEN
      RAISE EXCEPTION 'A tax invoice was issued for %; it cannot be deleted.', OLD.invoice_number
        USING ERRCODE = 'P0001';
    END IF;
    RETURN OLD;
  END IF;

  IF OLD.tax_invoice_issued_at IS NULL THEN
    RETURN NEW;
  END IF;

  IF NEW.tax_invoice_issued_at IS DISTINCT FROM OLD.tax_invoice_issued_at THEN
    RAISE EXCEPTION 'The tax invoice issue record of % cannot be changed.', OLD.invoice_number
      USING ERRCODE = 'P0001';
  END IF;

  IF (NEW.status IS DISTINCT FROM OLD.status AND NEW.status IN ('draft', 'voided'))
     OR NEW.invoice_number   IS DISTINCT FROM OLD.invoice_number
     OR NEW.customer_id      IS DISTINCT FROM OLD.customer_id
     OR NEW.issue_date       IS DISTINCT FROM OLD.issue_date
     OR NEW.date_of_supply   IS DISTINCT FROM OLD.date_of_supply
     OR NEW.subtotal         IS DISTINCT FROM OLD.subtotal
     OR NEW.tax_amount       IS DISTINCT FROM OLD.tax_amount
     OR NEW.total_amount     IS DISTINCT FROM OLD.total_amount
     OR NEW.discount_amount  IS DISTINCT FROM OLD.discount_amount
     OR NEW.document_discount IS DISTINCT FROM OLD.document_discount
     OR NEW.currency         IS DISTINCT FROM OLD.currency
     OR NEW.exchange_rate    IS DISTINCT FROM OLD.exchange_rate
     OR NEW.place_of_supply  IS DISTINCT FROM OLD.place_of_supply
     OR NEW.mode_of_payment  IS DISTINCT FROM OLD.mode_of_payment
     OR NEW.notes            IS DISTINCT FROM OLD.notes THEN
    RAISE EXCEPTION 'A tax invoice was issued for % on %. Raise a VAT credit note (or a supplementary invoice) instead of editing, reopening or voiding it.',
      OLD.invoice_number, to_char(OLD.tax_invoice_issued_at AT TIME ZONE 'Asia/Colombo', 'MM/DD/YYYY')
      USING ERRCODE = 'P0001';
  END IF;

  RETURN NEW;
END $$;

DROP TRIGGER IF EXISTS trg_guard_issued_tax_invoice ON public.invoices;
CREATE TRIGGER trg_guard_issued_tax_invoice
  BEFORE UPDATE OR DELETE ON public.invoices
  FOR EACH ROW EXECUTE FUNCTION public.guard_issued_tax_invoice();

CREATE OR REPLACE FUNCTION public.guard_issued_tax_invoice_items()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_ids uuid[];
  v_no  text;
BEGIN
  IF coalesce(current_setting('finthera.purge_tenant', true), '') = 'on' THEN
    RETURN coalesce(NEW, OLD);
  END IF;

  v_ids := CASE TG_OP
    WHEN 'INSERT' THEN ARRAY[NEW.invoice_id]
    WHEN 'DELETE' THEN ARRAY[OLD.invoice_id]
    ELSE ARRAY[OLD.invoice_id, NEW.invoice_id]
  END;

  SELECT i.invoice_number INTO v_no
    FROM public.invoices i
   WHERE i.id = ANY (v_ids) AND i.tax_invoice_issued_at IS NOT NULL
   LIMIT 1;

  IF v_no IS NOT NULL THEN
    RAISE EXCEPTION 'A tax invoice was issued for %; its lines cannot be changed. Raise a VAT credit note instead.', v_no
      USING ERRCODE = 'P0001';
  END IF;

  RETURN coalesce(NEW, OLD);
END $$;

DROP TRIGGER IF EXISTS trg_guard_issued_tax_invoice_items ON public.invoice_items;
CREATE TRIGGER trg_guard_issued_tax_invoice_items
  BEFORE INSERT OR UPDATE OR DELETE ON public.invoice_items
  FOR EACH ROW EXECUTE FUNCTION public.guard_issued_tax_invoice_items();
