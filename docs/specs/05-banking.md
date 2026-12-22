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

**Lifecycle** (statuses `in_progress → reconciled`, or `in_progress → discarded`; CHECK `bank_reconciliations_status_check`)
All reconciliation state changes are SECURITY DEFINER RPCs: tenant from the row + `assert_tenant_access`, role via
`assert_banking_writer()`, author ids via `users.auth_user_id`. Errors are `RECON_<CODE>: message`; the client shows
the message part (`reconErrorMessage` in `useBankReconciliation`).
1. *Start*: `useCreateReconciliation` → `start_bank_reconciliation(p_bank_account_id, p_statement_ending_date,
   p_statement_ending_balance, p_beginning_balance, p_service_charges=0, p_interest_earned=0, p_notes=null) → uuid`.
   Per-account advisory lock. Refuses `RECON_IN_PROGRESS_EXISTS` (one in progress per account, backed by the partial
   unique index `bank_reconciliations_one_in_progress`) and `RECON_DATE_NOT_AFTER_LAST` (statement date must be after
   the latest `reconciled` one). **Beginning balance is forced** to the previous reconciled `statement_ending_balance`;
   `p_beginning_balance` is used only for an account's first reconciliation. Copies candidate lines into
   `reconciliation_transactions` (posted, `entry_date <= statement date`, **no lower date bound**, excluding lines
   `cleared` in a `reconciled` reconciliation). Logs `reconciliation_started` (`candidate_lines`, `beginning_balance`,
   `beginning_balance_forced`).
2. *Match*: AI Match (`match-transactions`), Engine Match (`reconcile-engine action=match`), or manual (checkbox /
   `useBankFeeds`). All read candidates from this reconciliation's `reconciliation_transactions`, paged by
   `page.length`. Both edge fns return 409 unless the reconciliation is `in_progress` and unlocked, and 403 unless
   `can_write_banking()`; both checks run before anything is posted.
3. *Adjust*: `useCreateReconciliationAdjustment` → `add_reconciliation_adjustment(p_reconciliation_id, p_account_id,
   p_amount, p_type 'charge'|'interest', p_description, p_date) → uuid` (adjustment id). One transaction: JE
   (`reference 'RECON-ADJ'`, `source_type 'reconciliation_adjustment'`, `source_id` = adjustment id,
   `is_system_generated`) + lines (charge Dr account / Cr bank; interest Dr bank / Cr account) + adjustment row +
   bank line cleared + log. Refuses other-tenant or bank account (`RECON_BAD_ACCOUNT`) and closed periods.
4. *Complete*: `useCompleteReconciliation({id})` or engine `action=finalize`, both → `complete_bank_reconciliation(id)
   → jsonb`. Server decides: `RECON_NOT_BALANCED` (one cleared formula, round 2, |diff| ≥ 0.005), `RECON_PERIOD_CLOSED`
   (`fiscal_period_is_closed` on the statement date), `RECON_UNRESOLVED_FEED` (non-duplicate `unmatched|suggested`
   feed rows). Sets `status='reconciled'`, `cleared_balance`, `difference 0`, `reconciled_by/at`, **`locked_at/by`**,
   logs `reconciliation_completed`. The engine calls it as the caller (anon key + caller JWT), keeps its invariant
   check first, then writes the `locked` snapshot (non-fatal if that insert fails).
5. *Undo*: `useUndoReconciliation` → `undo_bank_reconciliation(id)`. Only the **latest** non-discarded reconciliation
   of the account (`RECON_NOT_LATEST`), period open. Reopens (clears `locked_at/by`, `reconciled_*`), un-clears lines,
   resets feed rows to `unmatched` with match fields null, logs. The UI shows Undo only on the latest row per account.
6. *Discard*: `useDiscardReconciliation` → `discard_bank_reconciliation(id)`, in-progress only. **Soft**: deletes the
   reconciliation's `reconciliation_transactions` and `bank_feed_transactions` (they hold RESTRICT FKs to
   `journal_lines`), sets `status='discarded'`, logs `reconciliation_discarded` with the adjustment JE ids. Row,
   logs, adjustments, snapshots and invariant log remain (snapshots/invariant log are immutable by trigger, so a hard
   delete would fail). Adjustment JEs stay posted; the user voids them separately. `useBankReconciliations` hides
   `discarded` rows.

**Cleared balance: one definition, used by the workspace, the engine and `complete_bank_reconciliation`**
`cleared_balance = beginning_balance + Σ(journal_lines.debit − credit)` over this reconciliation's
`reconciliation_transactions` with `cleared = true` (`reconciliation_cleared_sum(id)`, service_role only);
`difference = statement_ending_balance − cleared_balance`; balanced when `|difference| < 0.005`. Bank feed sums are
stored in snapshots (`bank_balance`) for information only and never gate completion. Snapshot `ledger_balance` = signed
sum of the reconciliation's candidate lines, not the full GL balance.

**Engine invariants**: only `cleared_matches_statement_delta` (expected `ending − beginning`, actual cleared sum).
A `double_entry_balance` check (bank account Σdebit = Σcredit) was removed 2026-12-06: it holds only at a zero balance,
so it failed every real finalize.

**Write model and protection**
- `bank_reconciliations`, `reconciliation_adjustments`: **RPC-only**. SELECT policy only (wrapped
  `(SELECT get_user_tenant_id())` / `(SELECT is_super_admin())`); INSERT/UPDATE/DELETE revoked from anon/authenticated.
- `reconciliation_transactions`, `bank_feed_transactions`, `reconciliation_logs` (insert): caller-writable (manual
  checkbox, `useBankFeeds`, `match-transactions`) for **banking writers** only: policies require
  `(SELECT can_write_banking())` + own tenant.
- `can_write_banking()` mirrors `usePermissions.canEdit("banking")`: Super/Primary/Company Admin yes; Reports Only,
  Time Tracking, Employee no; others need `user_permissions` module `banking` at `full_access|create_edit` (the table
  is empty today, so Accountant / Staff / Standard User are refused). `assert_banking_writer()` raises
  `RECON_FORBIDDEN` for anon/authenticated callers without it; machine callers pass.
- `guard_reconciliation_child_write_stmt()`: **statement-level** AFTER triggers with transition tables
  (`trg_guard_recon_tx_ins|upd|del`, `trg_guard_bank_feed_ins|upd|del`). Any insert/update/delete touching a child
  row whose reconciliation (old or new) exists and is not `in_progress` or is locked raises `RECON_LOCKED`
  (service_role included). Rows with `reconciliation_id` null, or whose reconciliation is gone, are unaffected.
  Keep it statement-level: the per-row version cost ~one parent lookup per candidate line on `start`.
- GL freeze (see 00-platform): `trg_guard_reconciled_journal_entry` (void / status change) and
  `trg_guard_reconciled_journal_line` (edit / delete) raise `RECON_ENTRY_RECONCILED` for lines cleared in a
  `reconciled` reconciliation. Lines in an in-progress reconciliation can be voided; their RESTRICT FKs still block
  `delete_journal_entry` and `undo_bank_statement_batch` until the reconciliation is discarded.
- `trg_block_locked_recon` raises only when both OLD and NEW `locked_at` are set, so undo can unlock.

**Data model notes**
- `reconciliation_transactions`: `UNIQUE (reconciliation_id, journal_line_id)` (`reconciliation_transactions_recon_line_uniq`);
  partial index `idx_recon_tx_line_cleared (journal_line_id) WHERE cleared`.
- `bank_feed_transactions.status` is the **only** feed status: `unmatched | suggested | matched | rule_matched`
  (CHECK `bank_feed_transactions_status_check`). Resolved = `matched | rule_matched`. The old `state` column was dropped.
  The lock lives on `bank_reconciliations.locked_at`, never on feed rows.
- Tests: `supabase/tests/bank_reconciliation_e2e.sql` (run by `npm run test:db`).

**Traps**
- Every upsert into `reconciliation_transactions` uses `onConflict: "reconciliation_id,journal_line_id"` and depends on the unique index.
- Never pass a list of line/JE/invoice ids in one `.in()`: the query string overflows past a few hundred ids. Do the set
  work in SQL, or chunk at ≤ 100 (`reconcile-engine` `enrichWithAp`, `match-transactions` `fetchOpenInvoices`).
- Don't add a lower date bound to candidate selection: old uncleared items must carry forward.
- Within one engine match run a ledger line is claimed at most once (`used` set), so two bank rows can't clear the same line.
- In a trigger function with transition tables, name `new_rows` / `old_rows` only inside a nested `IF TG_OP ...`
  block. `IF TG_OP = 'X' AND EXISTS (SELECT … FROM old_rows)` is planned as a whole and fails with 42P01 on INSERT.
- In `undo_bank_reconciliation` the parent is reopened *before* children are touched; in discard the children go
  *before* the status change. Reverse either order and the child-row trigger refuses.
- Don't write `bank_reconciliations` from the client or an edge fn's service-role client; add or extend an RPC.

**Open issues (2026-12-06)**
- (Fixed 2026-12-21) Migrations `20261206140000`, `…160000`, `…170000` (reconciliation), `…190000` and `…200000`
  (reversal model) were applied outside `apply_migration`. After checking each one's objects are live, they were
  recorded by hand in `supabase_migrations.schema_migrations` (version = file prefix, file text as `statements`). The
  MCP-applied `journal_entry_reconciled_in` row was renumbered `20261206172758` → `20261206180000` to match its file.
  `supabase migration list` now shows all six as local + remote. `bank_reconciliation_e2e.sql` passes live (rolled back).
- `start_bank_reconciliation` on the largest bank account (32,916 lines), as `authenticated`: ~5 s cold cache,
  ~1.4 s warm (8 s limit); the statement-level child guard adds ~70 ms. Re-measure if accounts pass ~50k lines.
- `reconcile-engine` deployed 2026-12-06 as **v5** and `match-transactions` 2026-12-21 as **v6** (`verify_jwt` on),
  with the status/role guards and finalize delegation.
- (Superseded 2026-12-06) The AR edge fns first refused to void a reconciled receipt (v6/v4). Under the reversal
  model (00-platform) they never void the original, so a reconciled receipt or `void_check` cheque is reversed
  instead: the original stays posted and cleared, `reversed_by` is set (the guard only fires on status changes) and
  the reversal's bank line is outstanding on the next reconciliation. Verified live (v7/v7/v5) and in
  `supabase/tests/reversal_model_e2e.sql`.
- `useGLVerification` still ignores its void error (verification tool, low risk).
- (Fixed 2026-12-21, v6) `match-transactions` took `bank_account_id` from the body, and rule JEs and AR receipts
  post to it. It now reads it from the reconciliation row (RLS-scoped). A body value is optional and must match,
  else 400. Its rate limit never ran: the caller-JWT client can't execute `consume_rate_limit` and the helper fails
  open. The limiter now gets a service-role client and keys on the caller's `users.id` (10/min) and the
  reconciliation's tenant (30/min). Verified live: a mismatched account gets 400, valid calls get 200 with
  `RateLimit-Remaining` counting down, and both counters are written.
- Not yet exercised end-to-end through the UI with a real statement.

## Cheques
`create_check`, `void_check` (`usePaymentVouchers`), `generate_recurring_checks` (+ edge wrapper, intentionally
unscheduled, "Run now" only). PDF `lib/checkPdf.ts`. Check: Dr expense lines / Cr bank. `void_check` (since
2026-12-06) keeps the cheque JE posted with `reversed_by`; the reversal has `reversal_of` and is also stored on
`payment_vouchers.reversal_journal_entry_id`.

## Invariants & traps
- `bank_statement_lines` RLS hoisted (fixed). Free-text search against it is a hit-set precompute, not per-row EXISTS.
- Auto-match prefers leaf accounts (`is_postable`) but parents are valid targets (`resolve.ts`).
- Edge fn `import-bank-statement` had undeployed changes as of 2026-12-01 (parent posting). Verify the deployed version.
