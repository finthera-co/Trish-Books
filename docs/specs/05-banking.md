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
Edge fns `match-transactions` (1.2k L, "AI Match": feed ↔ GL/AR, rules, AR inference) and `reconcile-engine`
(deterministic tiers, snapshots, invariants, finalize). Hooks `useBankReconciliation`, `useBankFeeds`,
`useReconciliationEngine`, `useReconciliationRules`. `_shared/ruleActions.ts` (rule JE auto-post, used by both fns).
UI: `BankReconciliation.tsx` → `bank-reconciliation/ReconciliationSetup` → `ReconciliationWorkspace`.

**Lifecycle**
1. *Start*: `useCreateReconciliation` → RPC `start_bank_reconciliation(p_bank_account_id, p_statement_ending_date,
   p_statement_ending_balance, p_beginning_balance, p_service_charges=0, p_interest_earned=0, p_notes=null) → uuid`.
   SECURITY DEFINER; tenant comes from the account row + `assert_tenant_access`. In one transaction it inserts the
   reconciliation, copies candidate lines into `reconciliation_transactions` (posted, `entry_date <= statement date`,
   **no lower date bound**, excluding lines `cleared` in a reconciliation whose `status='reconciled'`), and logs
   `reconciliation_started` with `details.candidate_lines`. Beginning balance = last reconciled
   `statement_ending_balance` (first one: user-entered).
2. *Match*: AI Match (`match-transactions`), Engine Match (`reconcile-engine action=match`), or manual (checkbox /
   `useBankFeeds` approve). All read candidates from this reconciliation's `reconciliation_transactions` rows, paged
   by `page.length`, never from the account's full history.
3. *Finalize*: client `useCompleteReconciliation` (sets `status='reconciled'`, no lock) or engine `action=finalize`
   (checks invariant + no unresolved feed rows, sets `status`, `reconciled_by/at`, `locked_at/by`, writes a `locked`
   snapshot). 4. *Undo*: `useUndoReconciliation` (client).

**Cleared balance: one definition, used by the workspace and the engine**
`cleared_balance = beginning_balance + Σ(journal_lines.debit − credit)` over this reconciliation's
`reconciliation_transactions` with `cleared = true`; `difference = statement_ending_balance − cleared_balance`;
balanced when `|difference| < 0.005`. Bank feed sums are stored in snapshots (`bank_balance`) for information only
and never gate finalize. Snapshot `ledger_balance` = signed sum of the reconciliation's candidate lines, not the full GL balance.

**Engine invariants**: only `cleared_matches_statement_delta` (expected `ending − beginning`, actual cleared sum).
A `double_entry_balance` check (bank account Σdebit = Σcredit) was removed 2026-12-06: it holds only at a zero balance,
so it failed every real finalize.

**Data model notes**
- `reconciliation_transactions`: `UNIQUE (reconciliation_id, journal_line_id)` (`reconciliation_transactions_recon_line_uniq`);
  partial index `idx_recon_tx_line_cleared (journal_line_id) WHERE cleared`.
- `bank_feed_transactions.status` is the **only** feed status: `unmatched | suggested | matched | rule_matched`
  (CHECK `bank_feed_transactions_status_check`). Resolved = `matched | rule_matched`. The old `state` column was dropped.
  The lock lives on `bank_reconciliations.locked_at` (trigger `trg_block_locked_recon`), never on feed rows.
- Tests: `supabase/tests/bank_reconciliation_e2e.sql` (run by `npm run test:db`).

**Traps**
- Every upsert into `reconciliation_transactions` uses `onConflict: "reconciliation_id,journal_line_id"` and depends on the unique index.
- Never pass a list of line/JE/invoice ids in one `.in()`: the query string overflows past a few hundred ids. Do the set
  work in SQL, or chunk at ≤ 100 (`reconcile-engine` `enrichWithAp`, `match-transactions` `fetchOpenInvoices`).
- Don't add a lower date bound to candidate selection: old uncleared items must carry forward.
- Within one engine match run a ledger line is claimed at most once (`used` set), so two bank rows can't clear the same line.

**Open issues (2026-12-06)**
- Migration `20261206140000_reconciliation_blocking_fixes.sql` **applied 2026-12-06** (via the SQL editor, so it is
  not in `supabase_migrations` history). `bank_reconciliation_e2e.sql` passed against the live schema (rolled back).
  `start_bank_reconciliation` on the largest bank account (32,916 lines) ran in 3.2 s as `authenticated` (8 s limit);
  re-measure if accounts grow much past ~60k lines.
- **Deploy pending (2026-12-06):** `reconcile-engine` + `match-transactions` NOT yet redeployed. The local Supabase CLI
  login has no access to this project (403). Until deployed, the live code still uses the dropped `state` column:
  Engine Match finds nothing to match, Engine finalize still 422s, and the old `ruleActions` (in both fns) posts a
  rule JE but its feed-row update fails silently, leaving the row `unmatched`. Manual matching is unaffected.
  Deploy both, then delete this bullet.
- Completion gating is client-side only (difference, closed period, orphan feed rows); client finalize does not set `locked_at`.
- Complete / undo / adjustment are multi-step client writes, not atomic (adjustment posts its JE before recording itself).
- Any past reconciliation can be undone, breaking the beginning-balance chain; undo doesn't reset feed statuses and
  can't run on an engine-locked reconciliation (lock trigger).
- Voiding a JE with reconciled lines isn't blocked (only `delete_journal_entry` guards).
- No guard against two in-progress reconciliations per account or a statement date before the last reconciled one.
- Write RLS policies are tenant-only (no role check) and use the unwrapped per-row helper form.
- `match-transactions` runs as the caller (anon key + caller JWT, so RLS applies; its "service role" comment is
  wrong) but keys its rate limit on tenant only (`userId: null`), and takes `bank_account_id` from the body rather
  than the reconciliation row.

## Cheques
`create_check`, `void_check` (`usePaymentVouchers`), `generate_recurring_checks` (+ edge wrapper, intentionally
unscheduled, "Run now" only). PDF `lib/checkPdf.ts`. Check: Dr expense lines / Cr bank.

## Invariants & traps
- `bank_statement_lines` RLS hoisted (fixed). Free-text search against it is a hit-set precompute, not per-row EXISTS.
- Auto-match prefers leaf accounts (`is_postable`) but parents are valid targets (`resolve.ts`).
- Edge fn `import-bank-statement` had undeployed changes as of 2026-12-01 (parent posting). Verify the deployed version.
