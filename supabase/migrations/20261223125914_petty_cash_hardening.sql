-- Petty cash hardening (2026-12-23).
--
-- Gaps found in the production-readiness review:
--   1. Voucher reversal ran in the browser as three separate writes: no atomicity,
--      no lock, no author, and it never set journal_entries.reversed_by, so the
--      original stayed "live" under the platform reversal model.
--   2. Any tenant user could UPDATE/DELETE posted vouchers, their lines,
--      replenishments and counts straight through PostgREST, or flip a draft to
--      'approved' without posting. The documents then disagreed with the GL.
--   3. post_pcv / post_pcr / post_pc_count read the document's status before
--      taking any lock, so two overlapping calls (double click, retry) could both
--      pass the draft check and both post.
--   4. generate_pcv_number was COUNT(*)+1: after any delete it hands out a number
--      that already exists, and two users creating vouchers at once collide.
--   5. revert_petty_cash_import_batch reversed every posted entry of the batch
--      without skipping already-reversed ones and never set reversed_by, so a
--      voucher reversed on its own would be reversed twice by a batch revert.
--
-- Fixes:
--   * reverse_pcv(): atomic, locked, mirrors the posted entry, links reversed_by,
--     own source key so the unique-source index forbids a second reversal.
--   * post_pcv / post_pcr / post_pc_count: lock the fund, then re-read the document
--     FOR UPDATE and re-check its state. Fund-then-document is the same order
--     post_imprest_replenishment uses, so the two cannot deadlock.
--     post_pcv also stamps source_type='petty_cash_voucher' / source_id=voucher,
--     so idx_je_unique_source is a backstop against any second live entry.
--   * pc_guard_direct_writes(): SECURITY INVOKER trigger on the five tables.
--     It only acts when current_user is authenticated/anon, i.e. a direct API
--     write. Every posting RPC is SECURITY DEFINER owned by postgres, so inside
--     them current_user = postgres and the guard steps aside. Do not make this
--     trigger function SECURITY DEFINER: current_user would always be its owner.
--   * Manual voucher numbers come from the import's locked serial
--     (next_pcv_serial_block / pcv_serial_sequences), assigned by the guard on
--     INSERT, so manual and imported vouchers share one sequence.
--     generate_pcv_number becomes a read-only preview of that serial.
--   * revert_petty_cash_import_batch skips reversed originals and sets reversed_by.

-- ─────────────────────────────────────────────────────────────────────────────
-- 1. Voucher numbering
-- ─────────────────────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.pc_assign_pcv_number(p_tenant_id uuid, p_year integer)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_serial INTEGER;
BEGIN
  PERFORM public.assert_tenant_access(p_tenant_id);
  v_serial := next_pcv_serial_block(p_tenant_id, p_year, 1);
  RETURN 'PCV-' || p_year::TEXT || '-' || lpad(v_serial::TEXT, greatest(4, length(v_serial::TEXT)), '0');
END;
$function$;

REVOKE ALL ON FUNCTION public.pc_assign_pcv_number(uuid, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.pc_assign_pcv_number(uuid, integer) TO authenticated, service_role;

-- Preview only (the form header). The real number is assigned on INSERT.
CREATE OR REPLACE FUNCTION public.generate_pcv_number(p_tenant_id uuid)
RETURNS text
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
  WITH y AS (SELECT EXTRACT(YEAR FROM CURRENT_DATE)::int AS yr),
  n AS (
    SELECT GREATEST(
      COALESCE((SELECT s.last_serial FROM public.pcv_serial_sequences s, y
                WHERE s.tenant_id = p_tenant_id AND s.year = y.yr), 0),
      COALESCE((SELECT MAX(regexp_replace(v.voucher_number, '^PCV-\d{4}-', '')::int)
                FROM public.petty_cash_vouchers v, y
                WHERE v.tenant_id = p_tenant_id
                  AND v.voucher_number ~ ('^PCV-' || y.yr::text || '-\d+$')), 0)
    ) + 1 AS nxt
  )
  SELECT 'PCV-' || y.yr::text || '-' || lpad(n.nxt::text, greatest(4, length(n.nxt::text)), '0')
  FROM y, n
  WHERE public.assert_tenant_access(p_tenant_id);
$function$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 2. Guard against direct API writes to posted documents
-- ─────────────────────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.pc_guard_direct_writes()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public'
AS $function$
DECLARE
  v_status TEXT;
  v_id     UUID;
BEGIN
  -- Only direct PostgREST writes are policed. SECURITY DEFINER RPCs run as their
  -- owner (postgres) and service-role edge functions are trusted.
  IF current_user NOT IN ('authenticated', 'anon') THEN
    RETURN COALESCE(NEW, OLD);
  END IF;

  IF TG_TABLE_NAME = 'petty_cash_vouchers' THEN
    IF TG_OP = 'INSERT' THEN
      IF NEW.status NOT IN ('draft', 'pending')
         OR NEW.journal_entry_id IS NOT NULL OR NEW.approved_at IS NOT NULL
         OR NEW.reversed_at IS NOT NULL OR NEW.replenishment_id IS NOT NULL
         OR NEW.reversal_voucher_id IS NOT NULL THEN
        RAISE EXCEPTION 'PC_LOCKED: a voucher is created as a draft and posted with post_pcv'
          USING ERRCODE = 'P0010';
      END IF;
      NEW.voucher_number := pc_assign_pcv_number(
        NEW.tenant_id, EXTRACT(YEAR FROM COALESCE(NEW.date, CURRENT_DATE))::int);
      RETURN NEW;

    ELSIF TG_OP = 'UPDATE' THEN
      IF OLD.status IN ('approved', 'reversed') THEN
        -- Attaching receipts is the only change allowed on a posted voucher.
        IF (to_jsonb(NEW) - 'receipt_urls') IS DISTINCT FROM (to_jsonb(OLD) - 'receipt_urls') THEN
          RAISE EXCEPTION 'PC_LOCKED: voucher % is posted; reverse it instead of editing it', OLD.voucher_number
            USING ERRCODE = 'P0010';
        END IF;
        RETURN NEW;
      END IF;
      IF NEW.status NOT IN ('draft', 'pending', 'rejected')
         OR NEW.journal_entry_id    IS DISTINCT FROM OLD.journal_entry_id
         OR NEW.approved_at         IS DISTINCT FROM OLD.approved_at
         OR NEW.reversed_at         IS DISTINCT FROM OLD.reversed_at
         OR NEW.replenishment_id    IS DISTINCT FROM OLD.replenishment_id
         OR NEW.reversal_voucher_id IS DISTINCT FROM OLD.reversal_voucher_id
         OR NEW.voucher_number      IS DISTINCT FROM OLD.voucher_number THEN
        RAISE EXCEPTION 'PC_LOCKED: approve a voucher with post_pcv and reverse it with reverse_pcv'
          USING ERRCODE = 'P0010';
      END IF;
      RETURN NEW;

    ELSE -- DELETE
      IF OLD.status IN ('approved', 'reversed') THEN
        RAISE EXCEPTION 'PC_LOCKED: voucher % is posted and cannot be deleted', OLD.voucher_number
          USING ERRCODE = 'P0010';
      END IF;
      RETURN OLD;
    END IF;

  ELSIF TG_TABLE_NAME = 'petty_cash_voucher_lines' THEN
    FOREACH v_id IN ARRAY ARRAY[
      CASE WHEN TG_OP <> 'INSERT' THEN OLD.voucher_id END,
      CASE WHEN TG_OP <> 'DELETE' THEN NEW.voucher_id END
    ] LOOP
      CONTINUE WHEN v_id IS NULL;
      SELECT status INTO v_status FROM petty_cash_vouchers WHERE id = v_id;
      IF v_status IN ('approved', 'reversed') THEN
        RAISE EXCEPTION 'PC_LOCKED: lines of a posted voucher cannot change'
          USING ERRCODE = 'P0010';
      END IF;
    END LOOP;
    RETURN COALESCE(NEW, OLD);

  ELSIF TG_TABLE_NAME = 'petty_cash_replenishments' THEN
    IF TG_OP = 'INSERT' THEN
      IF NEW.status <> 'draft' OR NEW.journal_entry_id IS NOT NULL THEN
        RAISE EXCEPTION 'PC_LOCKED: a replenishment is created as a draft and posted with post_pcr'
          USING ERRCODE = 'P0010';
      END IF;
    ELSIF TG_OP = 'UPDATE' THEN
      IF OLD.status <> 'draft'
         OR NEW.status NOT IN ('draft', 'cancelled')
         OR NEW.journal_entry_id IS DISTINCT FROM OLD.journal_entry_id THEN
        RAISE EXCEPTION 'PC_LOCKED: replenishment % is posted or can only change through post_pcr', OLD.replenishment_number
          USING ERRCODE = 'P0010';
      END IF;
    ELSIF OLD.status <> 'draft' THEN
      RAISE EXCEPTION 'PC_LOCKED: replenishment % is posted and cannot be deleted', OLD.replenishment_number
        USING ERRCODE = 'P0010';
    END IF;
    RETURN COALESCE(NEW, OLD);

  ELSIF TG_TABLE_NAME = 'petty_cash_counts' THEN
    IF TG_OP = 'INSERT' THEN
      IF NEW.status <> 'draft' OR NEW.journal_entry_id IS NOT NULL OR NEW.posted_at IS NOT NULL THEN
        RAISE EXCEPTION 'PC_LOCKED: a cash count is created as a draft and posted with post_pc_count'
          USING ERRCODE = 'P0010';
      END IF;
    ELSIF TG_OP = 'UPDATE' THEN
      IF OLD.status <> 'draft'
         OR NEW.status NOT IN ('draft', 'cancelled')
         OR NEW.journal_entry_id IS DISTINCT FROM OLD.journal_entry_id
         OR NEW.approved_by      IS DISTINCT FROM OLD.approved_by
         OR NEW.posted_at        IS DISTINCT FROM OLD.posted_at THEN
        RAISE EXCEPTION 'PC_LOCKED: cash count % is posted or can only change through post_pc_count', OLD.count_number
          USING ERRCODE = 'P0010';
      END IF;
    ELSIF OLD.status <> 'draft' THEN
      RAISE EXCEPTION 'PC_LOCKED: cash count % is posted and cannot be deleted', OLD.count_number
        USING ERRCODE = 'P0010';
    END IF;
    RETURN COALESCE(NEW, OLD);

  ELSIF TG_TABLE_NAME = 'petty_cash_count_denominations' THEN
    FOREACH v_id IN ARRAY ARRAY[
      CASE WHEN TG_OP <> 'INSERT' THEN OLD.count_id END,
      CASE WHEN TG_OP <> 'DELETE' THEN NEW.count_id END
    ] LOOP
      CONTINUE WHEN v_id IS NULL;
      SELECT status INTO v_status FROM petty_cash_counts WHERE id = v_id;
      IF v_status IS NOT NULL AND v_status <> 'draft' THEN
        RAISE EXCEPTION 'PC_LOCKED: denominations of a posted cash count cannot change'
          USING ERRCODE = 'P0010';
      END IF;
    END LOOP;
    RETURN COALESCE(NEW, OLD);
  END IF;

  RETURN COALESCE(NEW, OLD);
END;
$function$;

DROP TRIGGER IF EXISTS trg_pc_guard ON public.petty_cash_vouchers;
DROP TRIGGER IF EXISTS trg_pc_guard ON public.petty_cash_voucher_lines;
DROP TRIGGER IF EXISTS trg_pc_guard ON public.petty_cash_replenishments;
DROP TRIGGER IF EXISTS trg_pc_guard ON public.petty_cash_counts;
DROP TRIGGER IF EXISTS trg_pc_guard ON public.petty_cash_count_denominations;

CREATE TRIGGER trg_pc_guard BEFORE INSERT OR UPDATE OR DELETE ON public.petty_cash_vouchers
  FOR EACH ROW EXECUTE FUNCTION public.pc_guard_direct_writes();
CREATE TRIGGER trg_pc_guard BEFORE INSERT OR UPDATE OR DELETE ON public.petty_cash_voucher_lines
  FOR EACH ROW EXECUTE FUNCTION public.pc_guard_direct_writes();
CREATE TRIGGER trg_pc_guard BEFORE INSERT OR UPDATE OR DELETE ON public.petty_cash_replenishments
  FOR EACH ROW EXECUTE FUNCTION public.pc_guard_direct_writes();
CREATE TRIGGER trg_pc_guard BEFORE INSERT OR UPDATE OR DELETE ON public.petty_cash_counts
  FOR EACH ROW EXECUTE FUNCTION public.pc_guard_direct_writes();
CREATE TRIGGER trg_pc_guard BEFORE INSERT OR UPDATE OR DELETE ON public.petty_cash_count_denominations
  FOR EACH ROW EXECUTE FUNCTION public.pc_guard_direct_writes();

-- ─────────────────────────────────────────────────────────────────────────────
-- 3. Posting RPCs: lock fund, then re-read the document FOR UPDATE
-- ─────────────────────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.post_pcv(p_voucher_id uuid)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_tenant_id      UUID := get_user_tenant_id();
  v_user_id        UUID;
  v_fund_id        UUID;
  v_voucher        petty_cash_vouchers%ROWTYPE;
  v_coa_account_id UUID;
  v_balance        NUMERIC(14,2);
  v_je_id          UUID;
  v_line_total     NUMERIC(14,2);
  v_period_closed  BOOLEAN;
BEGIN
  SELECT id INTO v_user_id FROM users WHERE auth_user_id = auth.uid() LIMIT 1;

  SELECT petty_cash_account_id INTO v_fund_id
  FROM petty_cash_vouchers
  WHERE id = p_voucher_id AND tenant_id = v_tenant_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'VOUCHER_NOT_FOUND: %', p_voucher_id USING ERRCODE = 'P0001';
  END IF;

  -- Lock the fund first (same order as post_imprest_replenishment), then the voucher.
  v_balance := pc_locked_ledger_balance(v_fund_id, v_tenant_id);

  -- Re-read under a row lock: a concurrent post that won the race is now visible.
  SELECT * INTO v_voucher
  FROM petty_cash_vouchers
  WHERE id = p_voucher_id AND tenant_id = v_tenant_id
  FOR UPDATE;

  IF v_voucher.petty_cash_account_id IS DISTINCT FROM v_fund_id THEN
    RAISE EXCEPTION 'CONCURRENT_CHANGE: voucher % changed fund while posting, retry', v_voucher.voucher_number
      USING ERRCODE = 'P0007';
  END IF;

  IF v_voucher.status NOT IN ('draft', 'pending') THEN
    RAISE EXCEPTION 'INVALID_STATE: voucher is "%", only draft or pending vouchers can be posted', v_voucher.status
      USING ERRCODE = 'P0002';
  END IF;

  -- Period lock
  SELECT EXISTS (
    SELECT 1 FROM fiscal_periods
    WHERE tenant_id = v_tenant_id
      AND v_voucher.date BETWEEN period_start AND period_end
      AND status = 'closed'
  ) INTO v_period_closed;
  IF v_period_closed THEN
    RAISE EXCEPTION 'PERIOD_LOCKED: voucher date % is in a closed period', v_voucher.date
      USING ERRCODE = 'P0003';
  END IF;

  SELECT account_id INTO v_coa_account_id
  FROM petty_cash_accounts
  WHERE id = v_voucher.petty_cash_account_id;

  SELECT COALESCE(SUM(amount), 0) INTO v_line_total
  FROM petty_cash_voucher_lines
  WHERE voucher_id = p_voucher_id;

  IF v_line_total <= 0 THEN
    RAISE EXCEPTION 'EMPTY_VOUCHER: voucher has no positive line amounts' USING ERRCODE = 'P0004';
  END IF;

  IF ROUND(v_line_total, 2) <> ROUND(v_voucher.total_amount, 2) THEN
    RAISE EXCEPTION 'TOTAL_MISMATCH: line sum % <> header total %', v_line_total, v_voucher.total_amount
      USING ERRCODE = 'P0005';
  END IF;

  IF v_balance < v_line_total THEN
    RAISE EXCEPTION 'INSUFFICIENT_FUNDS: available %, required %', v_balance, v_line_total
      USING ERRCODE = 'P0006';
  END IF;

  INSERT INTO journal_entries (
    tenant_id, description, entry_date, status, is_system_generated,
    entry_type, reference, cash_flow_category, posted_at, created_by,
    source_type, source_id
  )
  VALUES (
    v_tenant_id,
    'Petty Cash Voucher ' || v_voucher.voucher_number,
    v_voucher.date, 'posted', true,
    'petty_cash', v_voucher.voucher_number, 'operating', now(), v_user_id,
    'petty_cash_voucher', p_voucher_id
  )
  RETURNING id INTO v_je_id;

  INSERT INTO journal_lines (journal_entry_id, account_id, debit, credit)
  SELECT v_je_id, account_id, amount, 0
  FROM petty_cash_voucher_lines
  WHERE voucher_id = p_voucher_id;

  INSERT INTO journal_lines (journal_entry_id, account_id, debit, credit)
  VALUES (v_je_id, v_coa_account_id, 0, v_line_total);

  UPDATE petty_cash_vouchers
  SET status = 'approved',
      approved_at = now(),
      journal_entry_id = v_je_id
  WHERE id = p_voucher_id;

  RETURN v_je_id;
END;
$function$;

CREATE OR REPLACE FUNCTION public.post_pcr(p_replenishment_id uuid)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_tenant_id      UUID := get_user_tenant_id();
  v_user_id        UUID;
  v_fund_id        UUID;
  v_rep            petty_cash_replenishments%ROWTYPE;
  v_coa_account_id UUID;
  v_float          NUMERIC(14,2);
  v_balance        NUMERIC(14,2);
  v_je_id          UUID;
  v_period_closed  BOOLEAN;
BEGIN
  SELECT id INTO v_user_id FROM users WHERE auth_user_id = auth.uid() LIMIT 1;

  SELECT petty_cash_account_id INTO v_fund_id
  FROM petty_cash_replenishments
  WHERE id = p_replenishment_id AND tenant_id = v_tenant_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'REPLENISHMENT_NOT_FOUND: %', p_replenishment_id USING ERRCODE = 'P0001';
  END IF;

  v_balance := pc_locked_ledger_balance(v_fund_id, v_tenant_id);

  SELECT * INTO v_rep
  FROM petty_cash_replenishments
  WHERE id = p_replenishment_id AND tenant_id = v_tenant_id
  FOR UPDATE;

  IF v_rep.petty_cash_account_id IS DISTINCT FROM v_fund_id THEN
    RAISE EXCEPTION 'CONCURRENT_CHANGE: replenishment % changed fund while posting, retry', v_rep.replenishment_number
      USING ERRCODE = 'P0007';
  END IF;

  IF v_rep.status <> 'draft' THEN
    RAISE EXCEPTION 'INVALID_STATE: replenishment is "%", only draft can be posted', v_rep.status
      USING ERRCODE = 'P0002';
  END IF;

  IF v_rep.amount <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: replenishment amount must be positive' USING ERRCODE = 'P0003';
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM fiscal_periods
    WHERE tenant_id = v_tenant_id
      AND v_rep.date BETWEEN period_start AND period_end
      AND status = 'closed'
  ) INTO v_period_closed;
  IF v_period_closed THEN
    RAISE EXCEPTION 'PERIOD_LOCKED: replenishment date % is in a closed period', v_rep.date
      USING ERRCODE = 'P0004';
  END IF;

  SELECT account_id, float_amount INTO v_coa_account_id, v_float
  FROM petty_cash_accounts
  WHERE id = v_rep.petty_cash_account_id;

  IF (v_balance + v_rep.amount) > v_float + 0.01 THEN
    RAISE EXCEPTION 'EXCEEDS_FLOAT: balance % + top-up % would exceed float %',
      v_balance, v_rep.amount, v_float
      USING ERRCODE = 'P0005';
  END IF;

  INSERT INTO journal_entries (
    tenant_id, description, entry_date, status, is_system_generated,
    entry_type, reference, cash_flow_category, posted_at, created_by
  )
  VALUES (
    v_tenant_id,
    'Petty Cash Replenishment ' || v_rep.replenishment_number,
    v_rep.date, 'posted', true,
    'petty_cash_replenishment', v_rep.replenishment_number, 'internal_transfer', now(), v_user_id
  )
  RETURNING id INTO v_je_id;

  INSERT INTO journal_lines (journal_entry_id, account_id, debit, credit) VALUES
    (v_je_id, v_coa_account_id, v_rep.amount, 0),
    (v_je_id, v_rep.bank_account_id, 0, v_rep.amount);

  UPDATE petty_cash_replenishments
  SET status = 'approved', journal_entry_id = v_je_id
  WHERE id = p_replenishment_id;

  RETURN v_je_id;
END;
$function$;

CREATE OR REPLACE FUNCTION public.post_pc_count(p_count_id uuid)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_tenant_id      UUID := get_user_tenant_id();
  v_user_id        UUID;
  v_fund_id        UUID;
  v_count          petty_cash_counts%ROWTYPE;
  v_coa_account_id UUID;
  v_book           NUMERIC(14,2);
  v_counted        NUMERIC(14,2);
  v_variance       NUMERIC(14,2);
  v_cos_account_id UUID;
  v_je_id          UUID;
  v_period_closed  BOOLEAN;
BEGIN
  SELECT id INTO v_user_id FROM users WHERE auth_user_id = auth.uid() LIMIT 1;

  SELECT petty_cash_account_id INTO v_fund_id
  FROM petty_cash_counts
  WHERE id = p_count_id AND tenant_id = v_tenant_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'COUNT_NOT_FOUND: %', p_count_id USING ERRCODE = 'P0001';
  END IF;

  -- Lock fund and freeze the book balance at this instant
  v_book := pc_locked_ledger_balance(v_fund_id, v_tenant_id);

  SELECT * INTO v_count
  FROM petty_cash_counts
  WHERE id = p_count_id AND tenant_id = v_tenant_id
  FOR UPDATE;

  IF v_count.petty_cash_account_id IS DISTINCT FROM v_fund_id THEN
    RAISE EXCEPTION 'CONCURRENT_CHANGE: count % changed fund while posting, retry', v_count.count_number
      USING ERRCODE = 'P0007';
  END IF;

  IF v_count.status <> 'draft' THEN
    RAISE EXCEPTION 'INVALID_STATE: count is "%", only draft can be posted', v_count.status
      USING ERRCODE = 'P0002';
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM fiscal_periods
    WHERE tenant_id = v_tenant_id
      AND v_count.count_date BETWEEN period_start AND period_end
      AND status = 'closed'
  ) INTO v_period_closed;
  IF v_period_closed THEN
    RAISE EXCEPTION 'PERIOD_LOCKED: count date % is in a closed period', v_count.count_date
      USING ERRCODE = 'P0003';
  END IF;

  SELECT account_id INTO v_coa_account_id
  FROM petty_cash_accounts
  WHERE id = v_count.petty_cash_account_id;

  SELECT COALESCE(SUM(subtotal), 0) INTO v_counted
  FROM petty_cash_count_denominations
  WHERE count_id = p_count_id;

  v_variance := ROUND(v_counted - v_book, 2);

  IF v_variance <> 0 THEN
    v_cos_account_id := ensure_cash_over_short_account(v_tenant_id);

    INSERT INTO journal_entries (
      tenant_id, description, entry_date, status, is_system_generated,
      entry_type, reference, cash_flow_category, posted_at, created_by
    )
    VALUES (
      v_tenant_id,
      'Petty Cash Count Variance ' || v_count.count_number,
      v_count.count_date, 'posted', true,
      'petty_cash_count', v_count.count_number, 'operating', now(), v_user_id
    )
    RETURNING id INTO v_je_id;

    IF v_variance < 0 THEN
      INSERT INTO journal_lines (journal_entry_id, account_id, debit, credit) VALUES
        (v_je_id, v_cos_account_id, ABS(v_variance), 0),
        (v_je_id, v_coa_account_id, 0, ABS(v_variance));
    ELSE
      INSERT INTO journal_lines (journal_entry_id, account_id, debit, credit) VALUES
        (v_je_id, v_coa_account_id, v_variance, 0),
        (v_je_id, v_cos_account_id, 0, v_variance);
    END IF;
  END IF;

  UPDATE petty_cash_counts
  SET status = 'posted',
      book_balance = v_book,
      counted_balance = v_counted,
      variance = v_variance,
      journal_entry_id = v_je_id,   -- NULL when variance is zero
      approved_by = v_user_id,
      posted_at = now()
  WHERE id = p_count_id;

  RETURN p_count_id;
END;
$function$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 4. reverse_pcv
-- ─────────────────────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.reverse_pcv(p_voucher_id uuid, p_date date DEFAULT NULL, p_reason text DEFAULT NULL)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_tenant_id     UUID := get_user_tenant_id();
  v_user_id       UUID;
  v_fund_id       UUID;
  v_voucher       petty_cash_vouchers%ROWTYPE;
  v_orig          journal_entries%ROWTYPE;
  v_date          DATE := COALESCE(p_date, CURRENT_DATE);
  v_rev_id        UUID;
  v_lines         INTEGER;
BEGIN
  SELECT id INTO v_user_id FROM users WHERE auth_user_id = auth.uid() LIMIT 1;

  SELECT petty_cash_account_id INTO v_fund_id
  FROM petty_cash_vouchers
  WHERE id = p_voucher_id AND tenant_id = v_tenant_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'VOUCHER_NOT_FOUND: %', p_voucher_id USING ERRCODE = 'P0001';
  END IF;

  -- Fund first, then voucher, then its entry (same order as the posting RPCs).
  PERFORM pc_locked_ledger_balance(v_fund_id, v_tenant_id);

  SELECT * INTO v_voucher
  FROM petty_cash_vouchers
  WHERE id = p_voucher_id AND tenant_id = v_tenant_id
  FOR UPDATE;

  IF v_voucher.status <> 'approved' OR v_voucher.reversed_at IS NOT NULL THEN
    RAISE EXCEPTION 'INVALID_STATE: voucher is "%", only an approved voucher can be reversed', v_voucher.status
      USING ERRCODE = 'P0002';
  END IF;

  IF v_voucher.journal_entry_id IS NULL THEN
    RAISE EXCEPTION 'NO_JOURNAL_ENTRY: voucher % has no posted entry to reverse', v_voucher.voucher_number
      USING ERRCODE = 'P0008';
  END IF;

  SELECT * INTO v_orig
  FROM journal_entries
  WHERE id = v_voucher.journal_entry_id AND tenant_id = v_tenant_id
  FOR UPDATE;

  IF NOT FOUND OR v_orig.status <> 'posted' OR v_orig.voided_at IS NOT NULL OR v_orig.reversed_by IS NOT NULL THEN
    RAISE EXCEPTION 'ALREADY_REVERSED: the entry behind voucher % is already reversed or voided', v_voucher.voucher_number
      USING ERRCODE = 'P0009';
  END IF;

  IF v_date < v_orig.entry_date THEN
    RAISE EXCEPTION 'INVALID_DATE: reversal date % is before the voucher''s posting date %', v_date, v_orig.entry_date
      USING ERRCODE = 'P0011';
  END IF;

  IF EXISTS (
    SELECT 1 FROM fiscal_periods
    WHERE tenant_id = v_tenant_id
      AND v_date BETWEEN period_start AND period_end
      AND status = 'closed'
  ) THEN
    RAISE EXCEPTION 'PERIOD_LOCKED: reversal date % is in a closed period', v_date
      USING ERRCODE = 'P0003';
  END IF;

  -- source key (petty_cash_voucher_reversal, original entry) is unique while live,
  -- so idx_je_unique_source refuses a second reversal even if the checks above were bypassed.
  INSERT INTO journal_entries (
    tenant_id, description, entry_date, status, is_system_generated,
    entry_type, reference, cash_flow_category, posted_at, created_by,
    source_type, source_id, reversal_of
  )
  VALUES (
    v_tenant_id,
    'Reversal: Petty Cash Voucher ' || v_voucher.voucher_number,
    v_date, 'posted', true,
    'petty_cash_reversal', 'REV-' || v_voucher.voucher_number,
    COALESCE(v_orig.cash_flow_category, 'operating'), now(), v_user_id,
    'petty_cash_voucher_reversal', v_orig.id, v_orig.id
  )
  RETURNING id INTO v_rev_id;

  -- Mirror what was actually posted (covers imported vouchers too).
  INSERT INTO journal_lines (journal_entry_id, tenant_id, account_id, debit, credit,
                             cost_center_id, customer_id, vendor_id, item_id, asset_id, memo)
  SELECT v_rev_id, v_tenant_id, jl.account_id, jl.credit, jl.debit,
         jl.cost_center_id, jl.customer_id, jl.vendor_id, jl.item_id, jl.asset_id, jl.memo
  FROM journal_lines jl
  WHERE jl.journal_entry_id = v_orig.id
  ORDER BY jl.seq;
  GET DIAGNOSTICS v_lines = ROW_COUNT;

  IF v_lines = 0 THEN
    RAISE EXCEPTION 'EMPTY_ENTRY: the entry behind voucher % has no lines', v_voucher.voucher_number
      USING ERRCODE = 'P0008';
  END IF;

  UPDATE journal_entries SET reversed_by = v_rev_id WHERE id = v_orig.id;

  UPDATE petty_cash_vouchers
  SET status = 'reversed', reversed_at = now()
  WHERE id = p_voucher_id;

  INSERT INTO audit_logs (tenant_id, user_id, action, table_name, record_id, details)
  VALUES (
    v_tenant_id, v_user_id, 'Petty Cash Voucher Reversed', 'petty_cash_vouchers', p_voucher_id,
    jsonb_build_object(
      'voucher_number', v_voucher.voucher_number,
      'journal_entry_id', v_orig.id,
      'reversal_entry_id', v_rev_id,
      'reversal_date', v_date,
      'amount', v_voucher.total_amount,
      'reason', p_reason
    )
  );

  RETURN v_rev_id;
END;
$function$;

REVOKE ALL ON FUNCTION public.reverse_pcv(uuid, date, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reverse_pcv(uuid, date, text) TO authenticated, service_role;

-- ─────────────────────────────────────────────────────────────────────────────
-- 5. Import revert: skip reversed originals, link reversed_by
-- ─────────────────────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.revert_petty_cash_import_batch(p_batch_id uuid, p_reason text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_caller   UUID := get_user_tenant_id();
  v_b        petty_cash_import_batches%ROWTYPE;
  v_user     UUID;
  v_fund_gl  UUID;
  e          RECORD;
  v_rev_date DATE;
  v_new_je   UUID;
  v_entries  INTEGER := 0;
  v_vouchers INTEGER := 0;
  v_net      NUMERIC(14,2) := 0;
BEGIN
  SELECT * INTO v_b FROM petty_cash_import_batches WHERE id = p_batch_id FOR UPDATE;

  IF v_b.id IS NULL THEN
    RAISE EXCEPTION 'BATCH_NOT_FOUND: import batch % does not exist', p_batch_id;
  END IF;
  IF v_b.tenant_id <> v_caller THEN
    RAISE EXCEPTION 'NOT_AUTHORIZED: import batch % belongs to another tenant', p_batch_id;
  END IF;
  IF v_b.status <> 'posted' THEN
    RAISE EXCEPTION 'BATCH_NOT_POSTED: only a posted batch can be reversed (batch is %)', v_b.status;
  END IF;

  SELECT id INTO v_user FROM users WHERE auth_user_id = auth.uid();
  SELECT account_id INTO v_fund_gl FROM petty_cash_accounts WHERE id = v_b.petty_cash_account_id;

  PERFORM set_config('app.pc_import_bulk', '1', true);

  FOR e IN
    SELECT je.id, je.entry_date, je.description, je.reference, je.entry_type
    FROM journal_entries je
    WHERE je.tenant_id = v_b.tenant_id
      AND je.status = 'posted'
      AND je.reversed_by IS NULL          -- a voucher reversed on its own is already undone
      AND je.id IN (
        SELECT DISTINCT journal_entry_id
        FROM petty_cash_import_lines
        WHERE batch_id = p_batch_id AND journal_entry_id IS NOT NULL
      )
    ORDER BY je.entry_date, je.id
    FOR UPDATE OF je
  LOOP
    IF EXISTS (
      SELECT 1 FROM fiscal_periods fp
      WHERE fp.tenant_id = v_b.tenant_id AND fp.status = 'closed'
        AND e.entry_date BETWEEN fp.period_start AND fp.period_end
    ) THEN
      SELECT min(fp.period_start) INTO v_rev_date
      FROM fiscal_periods fp
      WHERE fp.tenant_id = v_b.tenant_id
        AND fp.status <> 'closed'
        AND fp.period_start > e.entry_date;

      IF v_rev_date IS NULL THEN
        RAISE EXCEPTION
          'PERIOD_LOCKED: entry % sits in a closed period (%) and there is no open period after it to date the reversal into. Reopen the period first.',
          e.reference, e.entry_date;
      END IF;
    ELSE
      v_rev_date := e.entry_date;
    END IF;

    INSERT INTO journal_entries
      (tenant_id, entry_date, description, reference, status, posted_at,
       is_system_generated, entry_type, cash_flow_category,
       source_type, source_id, reversal_of, created_by)
    VALUES
      (v_b.tenant_id, v_rev_date,
       'Reversal: ' || e.description,
       'REV-' || coalesce(e.reference, e.id::TEXT),
       'posted', now(), true, e.entry_type || '_reversal', 'operating',
       'petty_cash_import_reversal', e.id, e.id, v_user)
    RETURNING id INTO v_new_je;

    INSERT INTO journal_lines (journal_entry_id, tenant_id, account_id, debit, credit, memo)
    SELECT v_new_je, v_b.tenant_id, jl.account_id, jl.credit, jl.debit, jl.memo
    FROM journal_lines jl
    WHERE jl.journal_entry_id = e.id;

    UPDATE journal_entries SET reversed_by = v_new_je WHERE id = e.id;

    SELECT v_net + coalesce(sum(jl.debit - jl.credit), 0) INTO v_net
    FROM journal_lines jl
    WHERE jl.journal_entry_id = e.id AND jl.account_id = v_fund_gl;

    v_entries := v_entries + 1;
  END LOOP;

  UPDATE petty_cash_vouchers v
  SET status = 'reversed', reversed_at = now()
  FROM petty_cash_import_lines l
  WHERE l.batch_id = p_batch_id
    AND l.voucher_id = v.id
    AND v.tenant_id = v_b.tenant_id
    AND v.status <> 'reversed';
  GET DIAGNOSTICS v_vouchers = ROW_COUNT;

  UPDATE petty_cash_import_batches
  SET status = 'reverted', reverted_at = now(),
      notes = coalesce(notes || E'\n', '') || 'Reversed: ' || coalesce(p_reason, '')
  WHERE id = p_batch_id;

  PERFORM recalc_budget_for_pc_import_batch(p_batch_id);
  PERFORM sync_pc_import_batch_transactions(p_batch_id);
  PERFORM set_config('app.pc_import_bulk', '0', true);

  RETURN jsonb_build_object(
    'batch_id',         p_batch_id,
    'entries_reversed', v_entries,
    'vouchers_reversed', v_vouchers,
    'net_reversed',     v_net,
    'closing_balance',  get_petty_cash_balance(v_b.petty_cash_account_id),
    'hash_released',    true
  );
END;
$function$;
