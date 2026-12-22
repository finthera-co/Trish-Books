-- ═══════════════════════════════════════════════════════════════════════════
-- Bank reconciliation: child-row freeze as statement-level triggers.
--
-- 20261206160000 added guard_reconciliation_child_write as a FOR EACH ROW
-- trigger on reconciliation_transactions and bank_feed_transactions. Its
-- per-row parent lookup made start_bank_reconciliation on a 32,916-line bank
-- account take 7.2 s (was 3.2 s; limit 8 s). Same rule, one set-based check per
-- statement over the transition tables: any written row whose reconciliation
-- exists and is not in progress (or is locked) raises RECON_LOCKED. Rows with
-- no reconciliation, or whose reconciliation is gone, are unaffected. UPDATE
-- checks both the old and the new parent.
-- ═══════════════════════════════════════════════════════════════════════════

DROP TRIGGER IF EXISTS trg_guard_recon_tx_write ON public.reconciliation_transactions;
DROP TRIGGER IF EXISTS trg_guard_bank_feed_write ON public.bank_feed_transactions;
DROP FUNCTION IF EXISTS public.guard_reconciliation_child_write();

CREATE OR REPLACE FUNCTION public.guard_reconciliation_child_write_stmt()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  -- Each transition table may be named only on a branch where it exists: the IF
  -- condition is planned as a whole, so `TG_OP = ... AND EXISTS (old_rows)` fails.
  IF TG_OP IN ('INSERT', 'UPDATE') THEN
    IF EXISTS (SELECT 1 FROM new_rows n
               JOIN public.bank_reconciliations br ON br.id = n.reconciliation_id
               WHERE br.status <> 'in_progress' OR br.locked_at IS NOT NULL) THEN
      RAISE EXCEPTION 'RECON_LOCKED: This reconciliation is completed; undo it before changing its lines'
        USING ERRCODE = 'P0001';
    END IF;
  END IF;
  IF TG_OP IN ('UPDATE', 'DELETE') THEN
    IF EXISTS (SELECT 1 FROM old_rows o
               JOIN public.bank_reconciliations br ON br.id = o.reconciliation_id
               WHERE br.status <> 'in_progress' OR br.locked_at IS NOT NULL) THEN
      RAISE EXCEPTION 'RECON_LOCKED: This reconciliation is completed; undo it before changing its lines'
        USING ERRCODE = 'P0001';
    END IF;
  END IF;
  RETURN NULL;
END;
$$;

-- A trigger with transition tables can fire on only one event, hence three per table.
CREATE TRIGGER trg_guard_recon_tx_ins AFTER INSERT ON public.reconciliation_transactions
  REFERENCING NEW TABLE AS new_rows
  FOR EACH STATEMENT EXECUTE FUNCTION public.guard_reconciliation_child_write_stmt();
CREATE TRIGGER trg_guard_recon_tx_upd AFTER UPDATE ON public.reconciliation_transactions
  REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows
  FOR EACH STATEMENT EXECUTE FUNCTION public.guard_reconciliation_child_write_stmt();
CREATE TRIGGER trg_guard_recon_tx_del AFTER DELETE ON public.reconciliation_transactions
  REFERENCING OLD TABLE AS old_rows
  FOR EACH STATEMENT EXECUTE FUNCTION public.guard_reconciliation_child_write_stmt();

CREATE TRIGGER trg_guard_bank_feed_ins AFTER INSERT ON public.bank_feed_transactions
  REFERENCING NEW TABLE AS new_rows
  FOR EACH STATEMENT EXECUTE FUNCTION public.guard_reconciliation_child_write_stmt();
CREATE TRIGGER trg_guard_bank_feed_upd AFTER UPDATE ON public.bank_feed_transactions
  REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows
  FOR EACH STATEMENT EXECUTE FUNCTION public.guard_reconciliation_child_write_stmt();
CREATE TRIGGER trg_guard_bank_feed_del AFTER DELETE ON public.bank_feed_transactions
  REFERENCING OLD TABLE AS old_rows
  FOR EACH STATEMENT EXECUTE FUNCTION public.guard_reconciliation_child_write_stmt();
