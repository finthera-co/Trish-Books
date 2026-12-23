# 06 — Petty cash

Purpose: imprest funds, vouchers (PCV), replenishments (PCR), cash counts, and Excel import of voucher sheets.

## Routes & pages (all under `/banking/petty-cash`)
`/` `PettyCash.tsx` · `/voucher/new`, `/voucher/:id` `PettyCashVoucherForm`, `PettyCashVoucherDetail` ·
`/replenishments` · `/counts`, `/counts/new`, `/counts/:id` `PettyCashCount(s)` · `/:id/ledger` `PettyCashLedger` ·
`/imports`, `/imports/:batchId` `PettyCashImports`, `PettyCashImportResults` · `/suspense` `PettyCashSuspenseClearing` ·
`/account-types` `PettyCashAccountTypes`. Components `petty-cash/*` (fund, transfer, import dialogs, voucher document).

## Data model
`petty_cash_accounts`, `petty_cash_vouchers`, `petty_cash_voucher_lines`, `petty_cash_replenishments`,
`petty_cash_counts`, `petty_cash_count_denominations`, `petty_cash_import_batches`, `petty_cash_import_lines`
(`journal_entry_id` links each line to its JE), `petty_cash_account_map` (label → account registry, per tenant),
`petty_cash_type_template`. Receipts in private bucket `petty-cash-receipts` under `<tenant_id>/…`
(read via `getReceiptSignedUrl`).

## Server surface
`post_pcv`, `post_pcr`, `post_imprest_replenishment`, `post_pc_count`, `generate_pcv_number`, `generate_pcr_number`,
`pc_next_document_number`, `next_pcv_serial_block`, `get_petty_cash_balance(_summary)`, `pc_unreimbursed_vouchers`.
Import: `post_petty_cash_import_batch`, `discard_…`, `revert_…`, `resolve_petty_cash_import_lines`,
`rectify_petty_cash_import_line`, `reclassify_petty_cash_suspense_lines`, `suggest_petty_cash_account` (advisory),
`create_petty_cash_expense_account` (refuses duplicate names), `petty_cash_account_type_registry`.
Trigger `trg_validate_pc_account_map` blocks unpostable mappings.
`reverse_pcv(voucher, date?, reason?)` reverses one approved voucher (manual or imported) atomically.
`pc_assign_pcv_number(tenant, year)` hands out the next voucher number. Trigger `trg_pc_guard` →
`pc_guard_direct_writes()` sits on funds, vouchers, voucher lines, replenishments, counts and count denominations
(see Invariants). Also: `reverse_pcr(repl, date?, reason?)`, `reverse_pc_count(count, date?, reason?)`,
`post_pc_transfer(from, to, amount, date, memo?)`, `post_pc_opening_float(fund, amount, date, reason?)` (admin only).
Helpers: `pc_assert_can_write()`, `pc_is_admin()`, `pc_current_user_id()`. Trigger `trg_pc_stamp_approver` fills
`approved_by` on every path that approves a voucher, including the import.
Columns added 2026-12-23: `petty_cash_vouchers.approved_by` (backfilled from the posting entry's author),
`petty_cash_accounts.require_separate_approver` (default false).

## Posting rules
Voucher: Dr expense lines / Cr petty cash fund (`source_type='petty_cash_voucher'`, `source_id`=voucher). Replenishment:
Dr fund / Cr bank. Count variance: Dr/Cr over/short. Import suspense is Asset-typed.
Transfer (`post_pc_transfer`): Dr target fund / Cr source fund, `entry_type='petty_cash_transfer'`, reference `PCT-YYYY-NNNN`
(`pc_next_document_number(...,'PCT')`), `cash_flow_category='internal_transfer'`.
Opening float (`post_pc_opening_float`): Dr fund / Cr Opening Balance Equity (`account_is_obe`, 3900 preferred),
`entry_type='opening_balance'`, `source_type='petty_cash_opening'`, `source_id`=fund (one live opening per fund).
Replenishment and count reversals use the voucher-reversal pattern: `entry_type`/`source_type` =
`petty_cash_replenishment_reversal` / `petty_cash_count_reversal`, `source_id`=original entry, and the document status
becomes `reversed`. Reversing an imprest replenishment clears `replenishment_id` on the vouchers it covered.
Voucher reversal (`reverse_pcv`): a mirror of the posted entry's lines, `entry_type='petty_cash_reversal'`,
`source_type='petty_cash_voucher_reversal'`, `source_id`=original entry, `reversal_of`=original. The original stays `posted` and
gets `reversed_by`, following the platform reversal model. The reversal date defaults to today, must be on or after the
original entry's date, and must fall in an open period. It writes an `audit_logs` row ("Petty Cash Voucher Reversed").

## Import design
Sheet columns `Date | Voucher No. | Name | Description | Account Type | Debit | Credit`. Group key =
`(date, voucher no, name)`. Generated `PCV-YYYY-NNNN`, with the sheet's number on `journal_entries.reference`.
Each JE's `source_id` = its voucher (unique-source index). Batch lookups go via import lines.
Bulk flag `app.pc_import_bulk` (keeps transaction sync, unlike the bank flag). Cost scales with voucher
groups: ~2k rows/200 vouchers ≈ 2.4s. 2k single-line vouchers ≈ 17s (batch the inserts if it bites).
Results grid keeps batch/tab/page in the URL and reads from staging tables.

## Invariants & traps (2026-12-23, migration `20261223125914_petty_cash_hardening`)
- **Posted documents are immutable through the API.** `trg_pc_guard` refuses (`PC_LOCKED`, SQLSTATE P0010) any direct
  INSERT/UPDATE/DELETE that would create a posted document, change or delete a posted voucher, its lines, a posted
  replenishment, a posted count or its denominations, or move a draft into `approved`/`reversed`. The one exception is
  `receipt_urls` on a posted voucher. Allowed voucher statuses for direct writes: `draft`/`pending`/`rejected`.
- The guard only polices `current_user IN ('authenticated','anon')`. SECURITY DEFINER RPCs (owner `postgres`) and
  service-role edge fns pass through. **Keep `pc_guard_direct_writes` SECURITY INVOKER**: as definer, current_user would
  always be its owner and the guard would silently stop guarding. A new RPC that writes these tables must be SECURITY DEFINER.
- **Voucher numbers are assigned by the server.** On a direct INSERT the guard overwrites `voucher_number` with
  `pc_assign_pcv_number`. That uses the import's locked serial `next_pcv_serial_block` / `pcv_serial_sequences`, so manual
  and imported vouchers share one sequence, and the year comes from the voucher date. `generate_pcv_number` is only a
  read-only preview for the form header, so show the number the insert returns. Counts and replenishments use
  `pc_next_document_number` (`pc_document_counters`).
- **Lock order: fund, then document, then journal entry.** `post_pcv`, `post_pcr`, `post_pc_count` and `reverse_pcv` read the
  fund id, call `pc_locked_ledger_balance` (fund `FOR UPDATE`), then re-read the document `FOR UPDATE` and re-check its
  status. Reading the status before the lock let two overlapping posts both pass. `post_imprest_replenishment` also locks
  fund before vouchers. Keep that order in any new RPC, or it can deadlock.
- `revert_petty_cash_import_batch` reverses only originals with `reversed_by IS NULL`, and sets `reversed_by`. A voucher
  reversed on its own earlier is skipped, not reversed twice.
- Reversing a voucher that was already reimbursed (`replenishment_id` set) is allowed. The fund then sits above its float,
  and the next imprest replenishment reports `IMPREST_MISMATCH` until a count or adjustment resolves it.
- `pc_locked_ledger_balance` sums `status='posted'` and ignores `voided_at`. Voided entries carry status `voided` in practice.

### Controls (2026-12-23, migration `20261223132548_petty_cash_controls`)
- **Authorization = edit access to Banking**, exactly the frontend's `canEdit("banking")`, via `can_write_banking()`.
  Admin roles (Super/Primary/Company Admin) always pass. Reports Only, Time Tracking and Employee never do. Other roles need a
  `user_permissions` row for `banking` with `full_access` or `create_edit`.
  - RLS: each petty cash table has read policies (unchanged) plus `pc_write_insert/update/delete` policies that add
    `(SELECT can_write_banking())`. There are no catch-all (`ALL`) policies left.
  - RPCs: every petty cash function that writes starts with `PERFORM pc_assert_can_write()` (`NOT_AUTHORIZED`, 42501). It
    was injected into the existing bodies by a DO block in the migration, so the line carries a
    `-- petty_cash_controls 2026-12-23` comment. **A new petty cash RPC must call it first.**
- **Admin-only:** `post_pc_opening_float`, and changing `require_separate_approver` (enforced by the guard, `PC_ADMIN_ONLY`).
- **Segregation of duties (per fund, off by default)** because the only live tenant has one user. When it is on,
  `post_pcv` refuses `SAME_APPROVER` if the caller prepared the voucher. `prepared_by` is forced to the caller on a direct
  INSERT and cannot change afterwards, so it can't be spoofed. Legacy vouchers with a NULL preparer can be approved by anyone.
- **Amount constraints:** `pcv_lines_amount_positive` (>0), `pcv_total_nonnegative`, `pcr_amount_positive`, `pcc_denom_valid`,
  `pca_float_nonnegative`. `journal_lines` itself still has no sign constraint (platform-wide; not added here).
- **Fund guard:** a fund with posted history cannot be relinked to another GL account or deleted (deactivate it instead).
- **Reversals never take a fund below zero** (`INSUFFICIENT_FUNDS`): `reverse_pcr`, `reverse_pc_count` (overage case).
- **Negative funds:** the fund card shows a warning when the balance is below zero, with "Post opening float" (admins)
  and "Record a bank top-up". Tenant 375600ca's fund sits at −644,842: 367 imported FY 2024/25 vouchers were posted with
  `allow_negative_balance` and there was no funding. It needs the real opening float and/or the year's bank top-ups from
  the company's records. Nothing has been posted for it (2026-12-23).

## Tests
`supabase/tests/petty_cash_*.sql` (probe harness, all roll back): run with
`npx supabase db query --linked --file <file>`. `petty_cash_voucher_lifecycle.sql` (35 probes) covers numbering, the guard,
post, the unique-source backstop, reversal, counts, and import revert after a single reversal.
`petty_cash_controls.sql` (33 probes) covers amount checks, preparer forcing, SoD, approved_by, non-admin and read-only roles
(it switches the fixture user's role inside the transaction), `reverse_pcr` (top-up, imprest, refusal below zero),
transfers, `reverse_pc_count`, the opening float, and the fund guard. The double-post race needs two
sessions and is not covered. The fund in fixture tenant e5e960b0 carries real activity (about −20.6M), and the import's
opening balance is the fund's **all-time** balance. Suites that post therefore adjust the fund to an exact figure with a
fixture entry. Never top it up by a fixed amount.
Vitest: `src/test/pettyCashImportParser.test.ts`, `src/test/pettyCashVoucherDocument.test.tsx`.

## Hooks / lib
`usePettyCash` (`useReverseVoucher` → `reverse_pcv`, `useTransferPettyCash` → `post_pc_transfer`, `useReverseReplenishment`,
`usePostOpeningFloat`, `useSetSeparateApprover`; **no petty cash hook writes journals from the client**),
`components/petty-cash/PCOpeningFloatDialog.tsx`, `useMyPermissions().isAdmin`, `usePettyCashCount` (`useReversePCCount`), `usePettyCashImport` (900 L), `lib/pettyCashImportParser.ts`.
