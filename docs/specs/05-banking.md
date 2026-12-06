# 05 — Banking

Purpose: bank accounts, Excel statement import into the GL, suspense clearing, bank reconciliation, cheques.

## Routes & pages
| Route | Page |
|---|---|
| `/accounting/bank-accounts` | `BankAccountsPage.tsx` |
| `/banking/statement-import` | `BankStatementImport.tsx` (+ `bank-import/ImportHistory`, `VerifyBatchDialog`) |
| `/banking/suspense-clearing` | `SuspenseClearing.tsx` (1.1k L) |
| `/banking/held-rows` | `HeldRows.tsx` |
| `/banking/import-rules` | `BankImportRules.tsx` |
| `/banking/reconciliation` | `BankReconciliation.tsx` (+ `bank-reconciliation/*`) |
| `/banking/write-checks`, `/checks/new`, `/checks/:id` | `PaymentVouchers.tsx`, `WriteCheck.tsx` (+ `checks/*`) |
| `/banking/recurring-checks` | `RecurringChecks.tsx` |

## Data model
Import: `bank_statement_batches`, `bank_statement_lines` (status resolved/suspense/held, reason codes),
`bank_categorization_rules`, `bank_category_account_map`, `bank_category_canonical_map`.
Recon: `bank_feed_transactions`, `bank_reconciliations`, `reconciliation_transactions`, `reconciliation_rules`,
`reconciliation_adjustments`, `reconciliation_logs`, `reconciliation_snapshots`, `reconciliation_invariant_log`.
Cheques: `payment_vouchers`, `recurring_check_templates(_lines)`. Storage bucket `bank-statements`.

## Statement import pipeline
`import-bank-statement` edge fn: parse all monthly sheets → resolve each line → post atomically via
`import_bank_statement_post` (`claim_bank_statement_periods` prevents double import; `get_or_create_derived_accounts`).
Shared logic lives in **two mirrored copies**: `src/lib/bankCategorization/*` and `supabase/functions/_shared/bankCategorization/*`.
Change both.
- Direction: statement Debit = money OUT → Dr category / Cr bank. Credit = money IN → Dr bank / Cr category.
- Resolution ladder: "suspense" word anywhere → Suspense first. Then Tier 1 (account_type → canonical → account),
  Tier 1b (direct name/code match against existing ledgers, unique only, acronym/synonym-aware `tokenSetKey`:
  W.H.T→wht, withholding tax→wht, VAT/NBT/ESC/PAYE), Tier 2 (exact description rule), Tier 4 (derive new
  ledger name from the account_type label via `deriveNameFromLabel`), Tier 3. `matchLineToAccount` tries
  account_type → description → name, because column detection is unreliable.
- Never guess: unresolved valid lines → Suspense (reason-coded). Corrupt lines → held, unposted.
- Bulk flag `app.bank_import_bulk` suppresses per-line budget recalc AND `sync_journal_to_transactions`.
- RPCs: `verify_bank_import_batch`, `undo_bank_statement_batch`, `void_bank_statement_batch`, `setup_bank_import_chart`,
  `clear_suspense_lines`, `split_suspense_line`, `amend_suspense_line_date`.
- Tests: `src/lib/bankCategorization/__tests__`, `npm run test:db` (`supabase/tests/bank_import_e2e.sql`).

## Reconciliation
Edge fns `match-transactions` (1.2k L, auto-match feed ↔ GL/AR) and `reconcile-engine` (snapshots + invariants).
Hooks `useBankReconciliation`, `useBankFeeds`, `useReconciliationEngine`, `useReconciliationRules`. `_shared/ruleActions.ts`.

## Cheques
`create_check`, `void_check` (`usePaymentVouchers`), `generate_recurring_checks` (+ edge wrapper, intentionally
unscheduled, "Run now" only). PDF `lib/checkPdf.ts`. Check: Dr expense lines / Cr bank.

## Invariants & traps
- `bank_statement_lines` RLS hoisted (fixed). Free-text search against it is a hit-set precompute, not per-row EXISTS.
- Auto-match prefers leaf accounts (`is_postable`) but parents are valid targets (`resolve.ts`).
- Edge fn `import-bank-statement` had undeployed changes as of 2026-12-01 (parent posting). Verify the deployed version.
