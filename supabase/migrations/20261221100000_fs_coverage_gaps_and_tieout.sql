-- Financial statements, phase 1 of the report-gap fixes (2026-12-21):
-- make the checks catch what they used to miss. No figure on any statement
-- changes; only rpc_fs_coverage's findings and the new rpc_fs_tieout.
--
-- 1. fs_lines.allowed_types: which account types a detail line may hold. Filled
--    from the line code for every seeded line (custom lines stay NULL =
--    unchecked). Drives the new WRONG_ACCOUNT_TYPE check, e.g. an Asset ledger
--    rolled onto "Expenses accumulated to date".
-- 2. UNMAPPED_ACCOUNT is basis-aware. On a statement that carries P&L at
--    closing balance (the SFP) an unmapped income/expense account is flagged
--    when it has a balance to date, not only when it moved in the period.
--    Before, 6000-01/6000-02 (464.86m, no movement this year) slipped through.
-- 3. UNMAPPED_BS_ACCOUNT: fixed the sum (the journal_entries filter sat in a
--    LEFT JOIN's ON clause, so voided and future-dated lines were counted).
--    On the SFP (balance at date) and CF (movement in period) it is now an
--    error, one row per account. Elsewhere it stays one summary warning.
-- 4. The statement is evaluated once per call instead of up to four times.
-- 5. rpc_fs_tieout(from, to): checks that the statements agree with each
--    other and with the ledger. Each statement has its own mapping, so they
--    drift apart silently when accounts are added (see 02-financial-reporting).

-- ---------------------------------------------------------------------------
-- 1. allowed_types
-- ---------------------------------------------------------------------------
ALTER TABLE public.fs_lines ADD COLUMN IF NOT EXISTS allowed_types text[];

COMMENT ON COLUMN public.fs_lines.allowed_types IS
  'Account types a detail line may hold (rpc_fs_coverage WRONG_ACCOUNT_TYPE). NULL = unchecked. Set from the line code by trg_fs_line_default_allowed_types.';

CREATE OR REPLACE FUNCTION public.fn_fs_default_allowed_types(p_line_code text)
RETURNS text[]
LANGUAGE sql
IMMUTABLE
SET search_path TO 'public'
AS $function$
  SELECT CASE
    -- Profit or loss: any of the five P&L types. Mixing inside P&L (interest
    -- income netted into finance costs, a COGS ledger under selling expenses)
    -- is a presentation choice, not an error.
    WHEN p_line_code IN ('REVENUE', 'COS', 'OTHER_OP_INCOME', 'SELLING_DIST', 'ADMIN_EXP',
                         'FINANCE_EXP', 'TAX_EXP', 'PL_INCOME_CUM', 'PL_EXPENSE_CUM',
                         'PL_INCOME_PERIOD', 'PL_EXPENSE_EX_TAX_PERIOD')
      THEN ARRAY['Income', 'Cost of Goods Sold', 'Expense', 'Other Income', 'Other Expense']
    -- Cash nets bank overdrafts, which are liabilities.
    WHEN p_line_code IN ('CASH_EQUIVALENTS', 'CASH_EQUIV', 'CLOSING_CASH')
      THEN ARRAY['Asset', 'Liability']
    WHEN p_line_code IN ('PPE', 'INTANGIBLES', 'DEFERRED_TAX_ASSET', 'INVENTORIES', 'TRADE_RECEIVABLES',
                         'PREPAYMENTS', 'DUE_FROM_RELATED', 'ASSETS', 'WC_INVENTORY', 'WC_RECEIVABLES',
                         'WC_PREPAYMENTS', 'PPE_PURCHASES', 'INTANGIBLE_PURCHASES', 'DEPRECIATION')
      THEN ARRAY['Asset']
    WHEN p_line_code IN ('LONG_TERM_LOANS', 'DEFERRED_TAX', 'RETIREMENT_BENEFIT', 'OTHER_PROVISIONS',
                         'TRADE_PAYABLES', 'ACCRUED_EXPENSES', 'CURRENT_TAX_LIABILITY', 'OTHER_CURRENT_LIAB',
                         'LIABILITIES', 'WC_PAYABLES', 'WC_ACCRUALS', 'LOAN_MOVEMENT')
      THEN ARRAY['Liability']
    -- Tax can sit as a receivable (overpaid) as well as a payable.
    WHEN p_line_code = 'TAX_PAID'
      THEN ARRAY['Liability', 'Asset']
    WHEN p_line_code IN ('STATED_CAPITAL', 'RE_CUM', 'EQUITY', 'EQUITY_FINANCING')
      THEN ARRAY['Equity']
    -- Declared-but-unpaid dividends are a liability.
    WHEN p_line_code = 'DIVIDENDS_PAID'
      THEN ARRAY['Equity', 'Liability']
    ELSE NULL
  END
$function$;

CREATE OR REPLACE FUNCTION public.fn_fs_line_default_allowed_types()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public'
AS $function$
BEGIN
  IF NEW.allowed_types IS NULL AND NEW.line_type = 'detail' THEN
    NEW.allowed_types := public.fn_fs_default_allowed_types(NEW.line_code);
  END IF;
  RETURN NEW;
END
$function$;

DROP TRIGGER IF EXISTS trg_fs_line_default_allowed_types ON public.fs_lines;
CREATE TRIGGER trg_fs_line_default_allowed_types
  BEFORE INSERT ON public.fs_lines
  FOR EACH ROW EXECUTE FUNCTION public.fn_fs_line_default_allowed_types();

UPDATE public.fs_lines l
SET allowed_types = public.fn_fs_default_allowed_types(l.line_code)
WHERE l.allowed_types IS NULL AND l.line_type = 'detail';

-- ---------------------------------------------------------------------------
-- 2-4. rpc_fs_coverage
-- ---------------------------------------------------------------------------
-- Every column is qualified: RETURNS TABLE names (account_id, account_code, ...)
-- shadow table columns inside plpgsql (two prior 42702 outages here).
CREATE OR REPLACE FUNCTION public.rpc_fs_coverage(p_statement_code text, p_date_from date, p_date_to date)
 RETURNS TABLE(issue_code text, severity text, account_id uuid, account_code text, account_name text, detail text, amount numeric)
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public'
 SET statement_timeout TO '30s'
AS $function$
DECLARE
  v_tenant         uuid := public.get_user_tenant_id();
  v_statement_id   uuid;
  v_period_id      uuid;
  v_vals           jsonb;
  v_cycle_msg      text;
  v_pl_types       text[] := ARRAY['Income', 'Cost of Goods Sold', 'Expense', 'Other Income', 'Other Expense'];
  v_pl_cumulative  boolean;
  v_profit_line    uuid;
  v_tb_profit      numeric;
  v_bs_count       int;
  v_bs_amount      numeric;
  v_idle_count     int;
BEGIN
  IF p_date_to < p_date_from THEN
    RAISE EXCEPTION 'Invalid range: date_to (%) precedes date_from (%)', p_date_to, p_date_from
      USING ERRCODE = '22007';
  END IF;

  SELECT s.id INTO v_statement_id FROM public.fs_statements s
  WHERE s.tenant_id = v_tenant AND s.code = p_statement_code;
  IF v_statement_id IS NULL THEN
    RAISE EXCEPTION 'No statement with code % for this tenant', p_statement_code USING ERRCODE = '42704';
  END IF;

  -- Same period lookup as fn_fs_eval_accounts, so audit openings agree.
  SELECT fp.id INTO v_period_id
  FROM public.fiscal_periods fp
  WHERE fp.tenant_id = v_tenant AND p_date_from BETWEEN fp.period_start AND fp.period_end
  ORDER BY fp.period_start DESC LIMIT 1;

  -- One evaluation, keyed by line_code, reused by every check below.
  BEGIN
    SELECT COALESCE(jsonb_object_agg(l.line_code, ev.value), '{}'::jsonb) INTO v_vals
    FROM public.fn_fs_eval_statement(v_statement_id, p_date_from, p_date_to) ev
    JOIN public.fs_lines l ON l.id = ev.line_id
    WHERE l.line_code IS NOT NULL;
  EXCEPTION WHEN OTHERS THEN
    IF SQLSTATE = '55000' THEN
      GET STACKED DIAGNOSTICS v_cycle_msg = MESSAGE_TEXT;
      RETURN QUERY SELECT 'CYCLE'::text, 'error'::text, NULL::uuid, NULL::text, NULL::text, v_cycle_msg, NULL::numeric;
      RETURN;
    ELSE
      RAISE;
    END IF;
  END;

  -- Does this statement carry P&L at closing balance (SFP "accumulated to
  -- date" lines)? Then an unmapped P&L account matters whenever it has a
  -- balance, not only when it moved in the period.
  v_pl_cumulative := p_statement_code = 'SFP' OR EXISTS (
    SELECT 1 FROM public.fs_lines l
    WHERE l.statement_id = v_statement_id AND l.line_type = 'detail'
      AND l.value_basis = 'cumulative' AND l.allowed_types && v_pl_types
  );

  -- UNMAPPED_ACCOUNT (error)
  RETURN QUERY
  WITH covered AS (
    SELECT DISTINCT e.out_account_id AS acc FROM public.fn_fs_line_accounts_expanded(v_statement_id) e
  ),
  pl AS (
    SELECT a.id AS acc, a.account_code AS code, a.account_name AS name
    FROM public.accounts a
    WHERE a.tenant_id = v_tenant AND a.account_type = ANY(v_pl_types)
      AND NOT EXISTS (SELECT 1 FROM covered c WHERE c.acc = a.id)
  ),
  mv AS (
    SELECT jl.account_id AS acc,
           SUM(CASE WHEN je.entry_date <  p_date_from THEN COALESCE(jl.credit,0) - COALESCE(jl.debit,0) ELSE 0 END) AS pre_cr,
           SUM(CASE WHEN je.entry_date >= p_date_from THEN COALESCE(jl.credit,0) - COALESCE(jl.debit,0) ELSE 0 END) AS per_cr
    FROM public.journal_lines jl
    JOIN public.journal_entries je ON je.id = jl.journal_entry_id
    WHERE je.tenant_id = v_tenant AND je.status = 'posted' AND je.voided_at IS NULL
      AND je.entry_date <= p_date_to
      AND (v_pl_cumulative OR je.entry_date >= p_date_from)
      AND jl.account_id IN (SELECT pl.acc FROM pl)
    GROUP BY jl.account_id
  ),
  ob AS (
    SELECT o.account_id AS acc, COALESCE(o.credit,0) - COALESCE(o.debit,0) AS cr
    FROM public.opening_balances o
    WHERE o.tenant_id = v_tenant AND v_period_id IS NOT NULL AND o.fiscal_period_id = v_period_id
      AND o.account_id IN (SELECT pl.acc FROM pl)
  ),
  valued AS (
    SELECT pl.acc, pl.code, pl.name,
           CASE WHEN v_pl_cumulative
                THEN COALESCE(ob.cr, mv.pre_cr, 0) + COALESCE(mv.per_cr, 0)
                ELSE COALESCE(mv.per_cr, 0)
           END AS amt
    FROM pl
    LEFT JOIN mv ON mv.acc = pl.acc
    LEFT JOIN ob ON ob.acc = pl.acc
  )
  SELECT 'UNMAPPED_ACCOUNT'::text, 'error'::text, v.acc, v.code, v.name,
         CASE WHEN v_pl_cumulative
              THEN 'Account carries a profit-or-loss balance to date but is not mapped to any line of this statement'
              ELSE 'Account has period movement but is not mapped to any line of this statement'
         END,
         round(v.amt, 2)
  FROM valued v
  WHERE abs(v.amt) > 0.005
  ORDER BY v.code;

  -- WRONG_ACCOUNT_TYPE: an account whose type the line does not take. An
  -- error when it moves this statement's figures; accounts with nothing on
  -- the line this period are summarised as one warning.
  RETURN QUERY
  WITH placed AS (
    SELECT ea.out_line_id AS line_id, ea.out_account_id AS acc, ea.out_value AS val
    FROM public.fn_fs_eval_accounts(v_statement_id, p_date_from, p_date_to) ea
  )
  SELECT 'WRONG_ACCOUNT_TYPE'::text, 'error'::text, a.id, a.account_code, a.account_name,
         'A ' || a.account_type || ' account sits on "' || l.label || '", which takes '
           || array_to_string(ARRAY(
                SELECT DISTINCT CASE WHEN t = ANY(v_pl_types) THEN 'income/expense' ELSE lower(t) END
                FROM unnest(l.allowed_types) t), ' or ')
           || ' accounts',
         round(p.val, 2)
  FROM placed p
  JOIN public.fs_lines l ON l.id = p.line_id
  JOIN public.accounts a ON a.id = p.acc
  WHERE l.allowed_types IS NOT NULL
    AND NOT (a.account_type = ANY(l.allowed_types))
    AND abs(COALESCE(p.val, 0)) > 0.005
  ORDER BY a.account_code;

  -- fn_fs_eval_accounts returns every placed account (zero or not), so the
  -- idle ones are simply its wrong-type rows that carry nothing.
  SELECT count(DISTINCT ea.out_account_id) INTO v_idle_count
  FROM public.fn_fs_eval_accounts(v_statement_id, p_date_from, p_date_to) ea
  JOIN public.fs_lines l ON l.id = ea.out_line_id
  JOIN public.accounts a ON a.id = ea.out_account_id
  WHERE l.allowed_types IS NOT NULL
    AND NOT (a.account_type = ANY(l.allowed_types))
    AND abs(COALESCE(ea.out_value, 0)) <= 0.005;
  IF v_idle_count > 0 THEN
    RETURN QUERY SELECT 'WRONG_ACCOUNT_TYPE'::text, 'warning'::text, NULL::uuid, NULL::text, NULL::text,
      v_idle_count || ' account(s) of the wrong type are mapped to lines of this statement but carry nothing this period — remap them before they do',
      NULL::numeric;
  END IF;

  -- UNMAPPED_BS_ACCOUNT. SFP: a balance at the date must be on the face.
  -- CF: any movement in the period must be explained by some line. Other
  -- statements: one summary warning (normal for a P&L).
  IF p_statement_code IN ('SFP', 'CF') THEN
    RETURN QUERY
    WITH covered AS (
      SELECT DISTINCT e.out_account_id AS acc FROM public.fn_fs_line_accounts_expanded(v_statement_id) e
    ),
    bs AS (
      SELECT a.id AS acc, a.account_code AS code, a.account_name AS name
      FROM public.accounts a
      WHERE a.tenant_id = v_tenant AND a.account_type IN ('Asset', 'Liability', 'Equity')
        AND NOT EXISTS (SELECT 1 FROM covered c WHERE c.acc = a.id)
    ),
    mv AS (
      SELECT jl.account_id AS acc,
             SUM(CASE WHEN je.entry_date <  p_date_from THEN COALESCE(jl.debit,0) - COALESCE(jl.credit,0) ELSE 0 END) AS pre_dr,
             SUM(CASE WHEN je.entry_date >= p_date_from THEN COALESCE(jl.debit,0) - COALESCE(jl.credit,0) ELSE 0 END) AS per_dr
      FROM public.journal_lines jl
      JOIN public.journal_entries je ON je.id = jl.journal_entry_id
      WHERE je.tenant_id = v_tenant AND je.status = 'posted' AND je.voided_at IS NULL
        AND je.entry_date <= p_date_to
        AND jl.account_id IN (SELECT bs.acc FROM bs)
      GROUP BY jl.account_id
    ),
    ob AS (
      SELECT o.account_id AS acc, COALESCE(o.debit,0) - COALESCE(o.credit,0) AS dr
      FROM public.opening_balances o
      WHERE o.tenant_id = v_tenant AND v_period_id IS NOT NULL AND o.fiscal_period_id = v_period_id
        AND o.account_id IN (SELECT bs.acc FROM bs)
    ),
    valued AS (
      SELECT bs.acc, bs.code, bs.name,
             CASE WHEN p_statement_code = 'SFP'
                  THEN COALESCE(ob.dr, mv.pre_dr, 0) + COALESCE(mv.per_dr, 0)
                  ELSE COALESCE(mv.per_dr, 0)
             END AS amt
      FROM bs
      LEFT JOIN mv ON mv.acc = bs.acc
      LEFT JOIN ob ON ob.acc = bs.acc
    )
    SELECT 'UNMAPPED_BS_ACCOUNT'::text, 'error'::text, v.acc, v.code, v.name,
           CASE WHEN p_statement_code = 'SFP'
                THEN 'Balance-sheet account carries a balance at this date but is not on any line of this statement'
                ELSE 'Balance-sheet account moved in this period but is not on any line of this cash flow, so its movement is missing'
           END,
           round(v.amt, 2)
    FROM valued v
    WHERE abs(v.amt) > 0.005
    ORDER BY v.code;
  ELSE
    WITH covered AS (
      SELECT DISTINCT e.out_account_id AS acc FROM public.fn_fs_line_accounts_expanded(v_statement_id) e
    ),
    bs AS (
      SELECT a.id AS acc
      FROM public.accounts a
      WHERE a.tenant_id = v_tenant AND a.account_type IN ('Asset', 'Liability', 'Equity')
        AND NOT EXISTS (SELECT 1 FROM covered c WHERE c.acc = a.id)
    ),
    mv AS (
      SELECT jl.account_id AS acc,
             SUM(CASE WHEN je.entry_date <  p_date_from THEN COALESCE(jl.debit,0) - COALESCE(jl.credit,0) ELSE 0 END) AS pre_dr,
             SUM(CASE WHEN je.entry_date >= p_date_from THEN COALESCE(jl.debit,0) - COALESCE(jl.credit,0) ELSE 0 END) AS per_dr
      FROM public.journal_lines jl
      JOIN public.journal_entries je ON je.id = jl.journal_entry_id
      WHERE je.tenant_id = v_tenant AND je.status = 'posted' AND je.voided_at IS NULL
        AND je.entry_date <= p_date_to
        AND jl.account_id IN (SELECT bs.acc FROM bs)
      GROUP BY jl.account_id
    ),
    ob AS (
      SELECT o.account_id AS acc, COALESCE(o.debit,0) - COALESCE(o.credit,0) AS dr
      FROM public.opening_balances o
      WHERE o.tenant_id = v_tenant AND v_period_id IS NOT NULL AND o.fiscal_period_id = v_period_id
        AND o.account_id IN (SELECT bs.acc FROM bs)
    ),
    valued AS (
      SELECT COALESCE(ob.dr, mv.pre_dr, 0) + COALESCE(mv.per_dr, 0) AS bal
      FROM bs
      LEFT JOIN mv ON mv.acc = bs.acc
      LEFT JOIN ob ON ob.acc = bs.acc
    )
    SELECT count(*), round(SUM(abs(v.bal)), 2) INTO v_bs_count, v_bs_amount
    FROM valued v
    WHERE abs(v.bal) > 0.005;

    IF COALESCE(v_bs_count, 0) > 0 THEN
      RETURN QUERY SELECT 'UNMAPPED_BS_ACCOUNT'::text, 'warning'::text, NULL::uuid, NULL::text, NULL::text,
        v_bs_count || ' balance-sheet account(s) carrying a balance at this date are not on this statement'
          || CASE WHEN p_statement_code = 'SOCI'
                  THEN ' — normal for a statement of comprehensive income, map them only if they belong on its face'
                  ELSE '' END,
        v_bs_amount;
    END IF;
  END IF;

  -- MISSING_PARAM
  RETURN QUERY
  SELECT 'MISSING_PARAM'::text, 'warning'::text, NULL::uuid, NULL::text, NULL::text,
         'Line "' || l.label || '" needs fs_parameters[' || l.param_key || '] for this period, which is not set — EPS will render blank',
         NULL::numeric
  FROM public.fs_lines l
  WHERE l.statement_id = v_statement_id AND l.line_type = 'per_share'
    AND NOT EXISTS (
      SELECT 1 FROM public.fs_parameters p
      WHERE p.tenant_id = v_tenant AND p.key = l.param_key
        AND v_period_id IS NOT NULL AND p.fiscal_period_id = v_period_id
    );

  -- TIE_OUT_VARIANCE, excluding P&L accounts parked off the profit roll-up.
  -- (rpc_fs_tieout compares against the whole ledger, parked accounts included.)
  SELECT l.id INTO v_profit_line FROM public.fs_lines l
  WHERE l.statement_id = v_statement_id AND l.line_code = 'PROFIT_FOR_YEAR';

  IF v_profit_line IS NOT NULL THEN
    WITH RECURSIVE in_profit(line_id) AS (
      SELECT v_profit_line
      UNION
      SELECT t.term_line_id
      FROM public.fs_line_terms t
      JOIN in_profit ip ON ip.line_id = t.line_id
    ),
    parked AS (
      SELECT e.out_account_id AS acc
      FROM public.fn_fs_line_accounts_expanded(v_statement_id) e
      WHERE NOT EXISTS (SELECT 1 FROM in_profit ip WHERE ip.line_id = e.out_line_id)
    )
    SELECT SUM(COALESCE(jl.credit,0) - COALESCE(jl.debit,0)) INTO v_tb_profit
    FROM public.accounts a
    JOIN public.journal_lines jl ON jl.account_id = a.id
    JOIN public.journal_entries je ON je.id = jl.journal_entry_id
    WHERE a.tenant_id = v_tenant
      AND a.account_type = ANY(v_pl_types)
      AND je.tenant_id = v_tenant AND je.status = 'posted' AND je.voided_at IS NULL
      AND je.entry_date BETWEEN p_date_from AND p_date_to
      AND a.id NOT IN (SELECT pk.acc FROM parked pk);

    IF abs(COALESCE((v_vals ->> 'PROFIT_FOR_YEAR')::numeric, 0) - COALESCE(v_tb_profit, 0)) > 0.005 THEN
      RETURN QUERY SELECT 'TIE_OUT_VARIANCE'::text, 'error'::text, NULL::uuid, NULL::text, NULL::text,
        'Profit for the year does not tie to the trial balance''s net P&L movement for this range',
        round(COALESCE((v_vals ->> 'PROFIT_FOR_YEAR')::numeric, 0) - COALESCE(v_tb_profit, 0), 2);
    END IF;
  END IF;

  -- BALANCE_VARIANCE: Total Assets must equal Total Equity + Liabilities.
  IF v_vals ? 'TOTAL_ASSETS' AND v_vals ? 'TOTAL_EQUITY_LIAB' THEN
    IF abs(COALESCE((v_vals ->> 'TOTAL_ASSETS')::numeric, 0) - COALESCE((v_vals ->> 'TOTAL_EQUITY_LIAB')::numeric, 0)) > 0.01 THEN
      RETURN QUERY SELECT 'BALANCE_VARIANCE'::text, 'error'::text, NULL::uuid, NULL::text, NULL::text,
        'Total Assets does not equal Total Equity and Liabilities as at this date',
        round(COALESCE((v_vals ->> 'TOTAL_ASSETS')::numeric, 0) - COALESCE((v_vals ->> 'TOTAL_EQUITY_LIAB')::numeric, 0), 2);
    END IF;
  END IF;
END
$function$;

-- ---------------------------------------------------------------------------
-- 5. rpc_fs_tieout
-- ---------------------------------------------------------------------------
-- line_code -> value for one statement, or NULL when the tenant has not set
-- that statement up or its formulas do not resolve (the check is then skipped).
CREATE OR REPLACE FUNCTION public.fn_fs_line_values(p_statement_code text, p_date_from date, p_date_to date)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SET search_path TO 'public'
AS $function$
DECLARE
  v_statement_id uuid;
  v_vals jsonb;
BEGIN
  SELECT s.id INTO v_statement_id FROM public.fs_statements s
  WHERE s.tenant_id = public.get_user_tenant_id() AND s.code = p_statement_code;
  IF v_statement_id IS NULL THEN
    RETURN NULL;
  END IF;

  BEGIN
    SELECT COALESCE(jsonb_object_agg(l.line_code, ev.value), '{}'::jsonb) INTO v_vals
    FROM public.fn_fs_eval_statement(v_statement_id, p_date_from, p_date_to) ev
    JOIN public.fs_lines l ON l.id = ev.line_id
    WHERE l.line_code IS NOT NULL;
  EXCEPTION WHEN SQLSTATE '55000' THEN
    RETURN NULL;  -- formula cycle; rpc_fs_coverage reports it on that statement
  END;
  RETURN v_vals;
END
$function$;

CREATE OR REPLACE FUNCTION public.rpc_fs_tieout(p_date_from date, p_date_to date)
 RETURNS TABLE(check_code text, statements text[], label text,
               left_label text, left_value numeric, right_label text, right_value numeric,
               difference numeric, status text)
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public'
 SET statement_timeout TO '30s'
AS $function$
DECLARE
  v_tenant uuid := public.get_user_tenant_id();
  v_soci jsonb;
  v_sfp  jsonb;
  v_cf   jsonb;
  v_soce jsonb;
  v_ledger_profit numeric;
BEGIN
  IF v_tenant IS NULL THEN
    RAISE EXCEPTION 'No tenant context' USING ERRCODE = '28000';
  END IF;
  IF p_date_to < p_date_from THEN
    RAISE EXCEPTION 'Invalid range: date_to (%) precedes date_from (%)', p_date_to, p_date_from
      USING ERRCODE = '22007';
  END IF;
  IF p_date_to - p_date_from > 3660 THEN
    RAISE EXCEPTION 'Range exceeds the 10-year reporting limit' USING ERRCODE = '22003';
  END IF;

  v_soci := public.fn_fs_line_values('SOCI', p_date_from, p_date_to);
  v_sfp  := public.fn_fs_line_values('SFP',  p_date_from, p_date_to);
  v_cf   := public.fn_fs_line_values('CF',   p_date_from, p_date_to);
  v_soce := public.rpc_changes_in_equity(p_date_from, p_date_to) -> 'current_period' -> 'closing_balance';

  SELECT COALESCE(SUM(COALESCE(jl.credit,0) - COALESCE(jl.debit,0)), 0) INTO v_ledger_profit
  FROM public.journal_lines jl
  JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.accounts a ON a.id = jl.account_id
  WHERE je.tenant_id = v_tenant AND je.status = 'posted' AND je.voided_at IS NULL
    AND je.entry_date BETWEEN p_date_from AND p_date_to
    AND a.account_type IN ('Income', 'Cost of Goods Sold', 'Expense', 'Other Income', 'Other Expense');

  RETURN QUERY
  WITH checks(ord, code, stmts, lbl, l_lbl, l_val, r_lbl, r_val, avail) AS (
    VALUES
      (1, 'PL_PROFIT_VS_LEDGER', ARRAY['SOCI'],
       'Profit for the year agrees with the ledger',
       'Profit and loss: profit for the year', (v_soci ->> 'PROFIT_FOR_YEAR')::numeric,
       'Ledger: income less expenses', v_ledger_profit,
       COALESCE(v_soci ? 'PROFIT_FOR_YEAR', false)),
      (2, 'CF_PROFIT_VS_PL', ARRAY['SOCI', 'CF'],
       'Cash flow starts from the same profit as the P&L',
       'Cash flow: profit before tax', (v_cf ->> 'PROFIT_BEFORE_TAX')::numeric,
       'Profit and loss: profit before tax', (v_soci ->> 'PBT')::numeric,
       COALESCE(v_cf ? 'PROFIT_BEFORE_TAX' AND v_soci ? 'PBT', false)),
      (3, 'SFP_EQUITY_VS_SOCE', ARRAY['SFP', 'SOCE'],
       'Balance sheet equity agrees with Changes in Equity',
       'Balance sheet: total equity', (v_sfp ->> 'TOTAL_EQUITY')::numeric,
       'Changes in Equity: closing total', (v_soce ->> 'Total')::numeric,
       COALESCE(v_sfp ? 'TOTAL_EQUITY' AND v_soce ? 'Total', false)),
      (4, 'CF_CASH_VS_SFP', ARRAY['CF', 'SFP'],
       'Cash flow closing cash agrees with the balance sheet',
       'Cash flow: cash at end of period', (v_cf ->> 'CLOSING_CASH')::numeric,
       'Balance sheet: cash and cash equivalents', (v_sfp ->> 'CASH_EQUIVALENTS')::numeric,
       COALESCE(v_cf ? 'CLOSING_CASH' AND v_sfp ? 'CASH_EQUIVALENTS', false))
  )
  SELECT c.code, c.stmts, c.lbl, c.l_lbl, round(c.l_val, 2), c.r_lbl, round(c.r_val, 2),
         CASE WHEN c.avail THEN round(COALESCE(c.l_val, 0) - COALESCE(c.r_val, 0), 2) END,
         CASE WHEN NOT c.avail THEN 'skipped'
              WHEN abs(COALESCE(c.l_val, 0) - COALESCE(c.r_val, 0)) > 0.01 THEN 'fail'
              ELSE 'ok' END
  FROM checks c
  ORDER BY c.ord;
END
$function$;

REVOKE ALL ON FUNCTION public.fn_fs_line_values(text, date, date) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.rpc_fs_tieout(date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_fs_line_values(text, date, date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.rpc_fs_tieout(date, date) TO authenticated;
