# 01 — Accounting core (GL)

Purpose: chart of accounts, manual journals, account registers, trial balance, fiscal periods,
opening balances. Every other module posts into the tables owned here.

## Routes & pages
| Route | Page | Notes |
|---|---|---|
| `/accounting/accounts` | `ChartOfAccounts.tsx` (1.3k L) | QBO-style tree, rollups, inline opening balance |
| `/accounting/accounts/:id/report` | `AccountReport.tsx` | single-account register |
| `/accounting/journals` | `JournalEntries.tsx` (1.6k L) | keyset-paged list, delete/unvoid |
| `/accounting/journals/:id[/edit]` | `JournalEntryView.tsx`, `JournalEntryEdit.tsx` | edit writes lines directly |
| `/accounting/ledger` | `Ledger.tsx` (1.4k L) | account register + `GeneralLedgerReport` |
| `/accounting/trial-balance` | `TrialBalance.tsx` | + imbalance drill-down |
| `/accounting/fiscal-periods` | `FiscalPeriods.tsx` | |
| `/accounting/opening-balances`, `/accounting/close-obe` | `OpeningBalances.tsx`, `CloseOBE.tsx` | OBE = Opening Balance Equity (3900) |
| `/accounting/gl-verify` | `GLVerification.tsx` | integrity checks |

## Data model
- `accounts`: `account_code`, `account_name`, `account_type` (8 canonical types), `account_subtype`,
  `parent_id`, `account_path`, `is_postable` (= has no children, NOT a posting block), `is_contra`,
  `control_account_type` ('CUSTOMER'/'VENDOR'). `account_categories`.
- `journal_entries`: `entry_date`, `status` ('posted'), `voided_at`, `source_type`/`source_id`,
  `reversal_of` / `reversed_by` (reversal pair, both posted, see 00-platform reversal model), `reference`, `cheque_number`, `entry_type`. `journal_lines`: see 00-platform.
- `fiscal_periods` (open/closed; `ensure_current_fiscal_period`, `is_period_closed`).
- `opening_balances` (unconstrained numeric, so round per row), `opening_balance_details`, `system_settings`.
- `account_settings`: per-tenant control-account pointers (`ap_account_id`, AR, customer advance, …)
  + approval workflow JSON. Completeness via `get_account_settings_completeness`.
- New tenants get NO default COA (only OBE 3900). Codes come from `next_account_code` / `accountCodeGenerator.ts`.

## Server surface
- Journal list: `list_journal_entries` (keyset), `count_journal_entries`, `journal_entry_stats`,
  `list_deleted_journal_entries`, `count_deleted_journal_entries`, `delete_journal_entry`, `unvoid_journal_entry`.
- Register: `account_ledger_page` (paged, returns `cum_debit/cum_credit`, so running balance = opening + cumulative),
  `account_ledger_totals`, `account_ledger_facets`, `account_ledger_lines` (whole window, exports),
  `account_opening_balance`, `account_earliest_entry_date`, `ledger_txn_type` (the only txn-type classifier, JS copy deleted).
- Aggregates: `gl_account_balances`, `gl_monthly_account_movements`, `rpc_gl_account_tree`,
  `rpc_gl_transactions`, `rpc_gl_integrity`.
- TB: `rpc_trial_balance(from,to,…)`, `rpc_trial_balance_diagnostics(from,to,bool)` (4 causes, residual must be 0).
- Edge fn `validate-journal-entry`: the create path for manual JEs. Service role: validates balance,
  memo length, cheque no., tenant ownership of customer/vendor/class tags. **Does not check role.**
- `seed-chart-of-accounts` edge fn exists but default seeding was removed 2026-06-13.

## Client surface
- Hooks: `useData.ts` (`useAccounts`, `useJournalEntries`*, `useAccountLedgerPage/Totals/Facets/Lines`, `useAccountOpeningBalance`, `useAccountEarliestEntryDate`), `useAccountSearch`,
  `useAccountCategories`, `useAccountSettings`, `useFiscalPeriodBalances` (`usePeriodAccountMovements`),
  `useGeneralLedger`, `useTrialBalance`, `useTrialBalanceDiagnostics`, `useGLVerification`,
  `useOpeningBalanceEquity`, `useOpeningBalanceSettings`, `useQuickBooksOBE`, `useJournalEntryDraft`, `useSubledger*`.
  *`useJournalEntries()` loads the whole table. Do not use it on new pages.
- Components: `chart-of-accounts/*`, `journal/SubledgerTagPicker`, `ledger/*`, `account-report/*`,
  `opening-balances/*`, `accounting/JournalPreview`, `reports/TrialBalanceImbalance`.
- Lib: `journalValidation.ts` (`controlEntityFor`, `isControlLineTagged`, memo limits mirrored server-side),
  `accountTypes.ts`, `accountBalances.ts`, `accountSort.ts`, `glReportModel/Export`, `trialBalanceModel/Workbook/Export`.

## Invariants & traps
- Manual JEs to AR/AP control accounts are allowed (warning only). An optional Customer/Vendor tag writes
  `journal_lines.customer_id/vendor_id`. Tagged manual JEs do NOT reach customer SOA / AR recon yet.
- Query-key prefix `["journal_entries", …]` is shared so posting mutations invalidate registers.
  Also invalidate `["period_account_movements"]`.
- `Reports.tsx` computes balances inline on purpose (pre-netted opening). Don't swap in `netAccountBalance` blindly.
- TB imbalance on the big production tenant = prior-period P&L never closed to RE (account 4020 likely
  mis-typed Income). This is a data issue, not a report bug.
- Search inputs debounce 300ms. Exports walk the RPC in 5000-row chunks (`fetchAccountLedgerAll`).
- Voiding, editing or deleting an entry with a line cleared in a completed bank reconciliation raises
  `RECON_ENTRY_RECONCILED` (triggers `trg_guard_reconciled_journal_entry` / `trg_guard_reconciled_journal_line`,
  see 00-platform and 05-banking). Show the error; don't swallow `update` errors on void paths. Reversing it (mirror
  JE + `reversed_by`) is allowed. Never void an entry that also gets a reversal: reports would undo it twice.

## Open issues (2026-12)
- `validate-journal-entry` redeploy needed for subledger tags on create path. No role check.
- Index.tsx is dead code (not routed) and still filters "Revenue".

## How to extend
New GL report → server-side aggregate RPC (SECURITY INVOKER, keyset/aggregated), hook in its own file,
never a whole-table client fetch. New posting source → its own `source_type`, distinct `source_id` per JE.
