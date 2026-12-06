# 02 — Financial reporting (statement engine)

Purpose: IFRS statements built from a tenant-configurable mapping engine, plus exports.

## Routes & pages
- `/reports/financial`: `Reports.tsx` (tabs: SOCI, SFP, CF, SOCE, TB, GL, PPE schedule)
- `/accounting/statement-mapping`: `FinancialStatementMapping.tsx` (map accounts → lines)
- `/reports/exports`: `DataExports.tsx` (`weekly-csv-export` edge fn, `export_logs`)

## Data model
`fs_statements` (code: `SOCI` | `SFP` | `CF`), `fs_lines` (tree, line_code, kind, sign),
`fs_line_accounts` (account → line, `cumulative` | `period` basis, `sign='invert'`), `fs_line_terms`
(formula lines), `fs_parameters`.

## Server surface
- `rpc_fs_statement(code, from, to, …)` evaluates a statement. `rpc_fs_statement_accounts` drills into a line.
- `rpc_fs_coverage` reports unmapped/duplicate accounts + `BALANCE_VARIANCE` (SFP). `rpc_fs_move_line`.
- Seeds (idempotent, per tenant): `rpc_fs_seed_soci`, `rpc_fs_seed_sfp`, `rpc_fs_seed_cf`.
- `fn_fs_line_accounts_expanded`: an unmapped parent's own postings ride on its nearest mapped child's line.
- `fs_link_depreciation_account`: auto-maps new depreciation ledgers into SOCI.
- `rpc_changes_in_equity` (SOCE) is bespoke, not on fs_lines (a movement matrix). Prior Year Adjustment is always 0.

## Client surface
Hooks `useFinancialStatements.ts`. Components `reports/FsStatementFace`, `StatementOfComprehensiveIncome`,
`StatementOfFinancialPosition`, `CashFlowStatement`, `ReportMasthead`. Lib `fsStatementModel.ts`,
`fsStatementWorkbook.ts`, `fsStatementExport.ts`, `fsMappingStandards.ts`, `reportExcel.ts`, `reportPdf.ts`,
`reportHeading.ts`, `reportFingerprint.ts`, `ppeSchedule.ts`.

## Invariants & traps
- No closing entries exist. SFP `PL_CUMULATIVE` and CF `NET_PROFIT_PERIOD` map **every** P&L account
  directly (not copied from SOCI). Adding a P&L account means it must land on those lines too.
- CF is indirect. Uniform `sign='invert'` on non-cash BS movements. No separate tax-paid line (profit after tax).
- These RPCs must stay write-free (no temp tables), see read-only txn trap in 00-platform.
- Every report counts `status='posted' AND voided_at IS NULL`. A reversed document is **two** posted entries
  (original with `reversed_by` + reversal) that net to zero. Don't filter out `reversed_by IS NOT NULL` rows (that
  would leave the reversal alone) and never void an original that also has a reversal (00-platform reversal model).
- Always alias/qualify columns (two prior `42702` outages in `rpc_fs_coverage`/eval).
- `Reports.tsx` still loads some data client-side (asset tables). GeneralLedgerReport also loads too much. Migrate to RPCs when touched.

## How to extend
New statement = new `fs_statements.code` + `rpc_fs_seed_<code>()` + coverage checks guarded by line_code.
Don't build bespoke account_subtype string-matching classifiers (subtype spellings are inconsistent).
