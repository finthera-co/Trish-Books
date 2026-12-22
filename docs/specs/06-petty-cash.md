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

## Posting rules
Voucher: Dr expense lines / Cr petty cash fund. Replenishment: Dr fund / Cr bank. Count variance: Dr/Cr over/short.
Import suspense is Asset-typed.

## Import design
Sheet columns `Date | Voucher No. | Name | Description | Account Type | Debit | Credit`. Group key =
`(date, voucher no, name)`. Generated `PCV-YYYY-NNNN`, with the sheet's number on `journal_entries.reference`.
Each JE's `source_id` = its voucher (unique-source index). Batch lookups go via import lines.
Bulk flag `app.pc_import_bulk` (keeps transaction sync, unlike the bank flag). Cost scales with voucher
groups: ~2k rows/200 vouchers ≈ 2.4s. 2k single-line vouchers ≈ 17s (batch the inserts if it bites).
Results grid keeps batch/tab/page in the URL and reads from staging tables.

## Hooks / lib
`usePettyCash`, `usePettyCashCount`, `usePettyCashImport` (900 L), `lib/pettyCashImportParser.ts`.
