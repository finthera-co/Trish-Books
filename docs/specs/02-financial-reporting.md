# 02 — Financial reporting (statement engine)

Purpose: IFRS statements built from a tenant-configurable mapping engine, plus exports.

## Routes & pages
- `/reports/financial`: `Reports.tsx` (tabs: SOCI, SFP, CF, SOCE, TB, GL, PPE schedule)
- `/accounting/statement-mapping`: `FinancialStatementMapping.tsx` (map accounts → lines)
- `/reports/exports`: `DataExports.tsx` (`weekly-csv-export` edge fn, `export_logs`)

## Data model
`fs_statements` (code: `SOCI` | `SFP` | `CF`), `fs_lines` (tree, line_code, kind, sign, `allowed_types text[]`),
`fs_line_accounts` (account → line, `cumulative` | `period` basis, `sign='invert'`), `fs_line_terms`
(formula lines), `fs_parameters`.

## Server surface
- `rpc_fs_statement(code, from, to, …)` evaluates a statement. `rpc_fs_statement_accounts` drills into a line.
- `rpc_fs_coverage(code, from, to)` issue codes: `UNMAPPED_ACCOUNT` (P&L account off the statement; on a statement with
  cumulative P&L lines, i.e. the SFP, judged on its balance to date, else on period movement), `UNMAPPED_BS_ACCOUNT`
  (SFP: balance at date, CF: movement in period, both **error, one row per account**; other statements: one summary
  warning), `WRONG_ACCOUNT_TYPE` (account type not in the line's `allowed_types`: error when it carries a value, else one
  summary warning), `TIE_OUT_VARIANCE`, `BALANCE_VARIANCE`, `MISSING_PARAM`, `CYCLE`. Evaluates the statement once.
- `fs_lines.allowed_types`: filled from the line code by `fn_fs_default_allowed_types` (BEFORE INSERT trigger
  `trg_fs_line_default_allowed_types`; existing lines backfilled 2026-12-21). Checked by **class**: any of the five P&L
  types on a P&L line, Asset / Liability / Equity on balance-sheet lines, Asset+Liability on cash lines (overdrafts).
  NULL = unchecked (custom lines). A new seeded line code needs an entry there.
- `rpc_fs_tieout(from, to)`: cross-statement checks, status `ok | fail | skipped` (skipped = statement not set up):
  SOCI profit vs ledger P&L, CF `PROFIT_BEFORE_TAX` vs SOCI `PBT`, SFP `TOTAL_EQUITY` vs SOCE closing Total, CF
  `CLOSING_CASH` vs SFP `CASH_EQUIVALENTS`. Helper `fn_fs_line_values(code, from, to)` → jsonb line_code→value.
- `rpc_fs_move_line`.
- Seeds (idempotent, per tenant): `rpc_fs_seed_soci`, `rpc_fs_seed_sfp`, `rpc_fs_seed_cf`.
- `fn_fs_line_accounts_expanded`: an unmapped parent's own postings ride on its nearest mapped child's line.
- `fs_link_depreciation_account`: auto-maps new depreciation ledgers into SOCI.
- `rpc_changes_in_equity` (SOCE) is bespoke, not on fs_lines (a movement matrix). Prior Year Adjustment is always 0.

## Client surface
Hooks `useFinancialStatements.ts` (`useFsCoverage`, `useFsTieout`, …). `FsStatementFace` groups account-level
coverage errors into one notice per issue code and shows failed tie-out checks that involve the statement on screen;
both gate exports behind the acknowledgement dialog. Components `reports/FsStatementFace`, `StatementOfComprehensiveIncome`,
`StatementOfFinancialPosition`, `CashFlowStatement`, `ReportMasthead`. Lib `fsStatementModel.ts`,
`fsStatementWorkbook.ts`, `fsStatementExport.ts`, `fsMappingStandards.ts`, `reportExcel.ts`, `reportPdf.ts`,
`reportHeading.ts`, `reportFingerprint.ts`, `ppeSchedule.ts`.

## Invariants & traps
- No closing entries exist. SFP `PL_CUMULATIVE` and CF `NET_PROFIT_PERIOD` map **every** P&L account
  directly (not copied from SOCI). Adding a P&L account means it must land on those lines too.
- CF is indirect. Uniform `sign='invert'` on non-cash BS movements. Starts from `PROFIT_BEFORE_TAX` (income − expenses excl. tax) with a separate `TAX_PAID` line.
- These RPCs must stay write-free (no temp tables), see read-only txn trap in 00-platform.
- Every report counts `status='posted' AND voided_at IS NULL`. A reversed document is **two** posted entries
  (original with `reversed_by` + reversal) that net to zero. Don't filter out `reversed_by IS NOT NULL` rows (that
  would leave the reversal alone) and never void an original that also has a reversal (00-platform reversal model).
- Always alias/qualify columns (two prior `42702` outages in `rpc_fs_coverage`/eval).
- `Reports.tsx` still loads some data client-side (asset tables). GeneralLedgerReport also loads too much. Migrate to RPCs when touched.

## Open issues (2026-12-21, report-gap plan; phase 1 = checks, done)
Audit of SOCI/SFP/CF/TB on the two seeded tenants found: CF `OPENING_CASH` is a plug (`CLOSING_CASH − NET_CHANGE`) so
the CF can't show it doesn't reconcile, and `CLOSING_CASH` has no accounts on either tenant; no SFP/CF catch-all lines
(OBE 3900 has nowhere to go); each statement maps P&L separately so they drift (tie-out now flags it); TB opens P&L at
0 with no retained-earnings line, so it never balances once prior-period P&L exists; audit openings (dated at fiscal
period start) are combined with movements from `p_date_from` in `rpc_trial_balance`, `fn_fs_eval_accounts` and
coverage (wrong for a mid-period start; latent, `opening_balances` is empty); SOCE drops NULL-subtype equity accounts.
Planned: phase 2 `'opening'` value basis + real opening cash + `CASH_RECON_VARIANCE`; phase 3 `auto_select` lines (one
P&L definition, "unclassified" catch-alls, new standard lines); phase 4 TB retained-earnings row + mid-period fix.
`WRONG_ACCOUNT_TYPE` detail says "A Asset": fix the article when phase 2 recreates `rpc_fs_coverage`.

## How to extend
New statement = new `fs_statements.code` + `rpc_fs_seed_<code>()` + coverage checks guarded by line_code.
Don't build bespoke account_subtype string-matching classifiers (subtype spellings are inconsistent).
