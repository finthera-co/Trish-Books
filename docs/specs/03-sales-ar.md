# 03 — Sales & Accounts Receivable

Purpose: quote → invoice → approval → post → receive payment / credit note / write-off, with tax and FX.

## Routes & pages
| Route | Page |
|---|---|
| `/sales/invoices`, `/sales/invoices/new`, `/sales/invoices/:id/edit` | `Invoices.tsx` (1.4k L), `CreateInvoice.tsx` (1.4k L) |
| `/sales/approvals` | `InvoiceApprovals.tsx` |
| `/sales/receipts`, `/accounting/receive-payment` | `Receipts.tsx`, `ReceivePayment.tsx` |
| `/accounting/credit-notes` | `CreditNotePage.tsx` |
| `/sales/quotes` | `Quotes.tsx` |
| `/sales/customers[/:id[/statement]]` | `CustomersPage`, `CustomerDetail`, `CustomerStatement` |
| `/sales/recurring-invoices` | `RecurringInvoices.tsx` |
| `/sales/deposits` | `Deposits.tsx` |
| `/sales/products-taxes`, `/sales/products/:id` | `ProductsTaxes.tsx`, `ProductDetail.tsx` |
| `/sales/invoice-templates`, `/sales/invoices/designer` | `InvoiceTemplates`, `InvoiceTemplateDesigner` |
| `/sales/number-register` | `InvoiceSerialRegister.tsx` |
| `/sales/discount-calculator` | `DiscountCalculator.tsx` |
| `/accounting/ar-aging`, `/accounting/foreign-exchange` | `ARAgingReport`, `ForeignExchange` |

## Data model
`customers`, `customer_addresses`, `customer_accounts`, `invoices` (status, `posting_status`, `approval_status`,
`approval_step/_steps_total/_step_name`, currency, fx, `tax_invoice_issued_at/_by/_copy_count`), `invoice_items`, `invoice_attachments` (private bucket path),
`invoice_templates`, `invoice_serial_register`, `invoice_receipts`, `invoice_emails`, `invoice_approval_history`,
`payments_received`, `payment_received_allocations`, `customer_deposits`, `deposit_applications`,
`ar_credit_notes`, `ar_credit_note_items`, `ar_transactions` (canonical AR subledger), `ar_subledger` (legacy mirror),
`ar_fx_revaluations`, `quotes`, `quote_items`, `recurring_invoices`, `recurring_invoice_items`, `products`, `taxes`.
**`invoices` has NO `amount_paid`/`balance_due`.** Both are computed (in `useInvoices`) from allocations
(excluding voided receipts) and credit notes.

## Server surface
- `post-invoice` edge fn: `post` (approval-gated, closed-period guard, tax recompute, serial) and `unpost`
  (reversal dated at the original date, original linked via `reversed_by`, reverse tax, delete AR rows, back to draft). `isSystem` bypasses the rate limit.
- `post-payment-received`: `post` (multi-invoice allocation, WHT, realized FX, overpayment → deposit,
  deposit-funded, idempotent via `request_id`) / `void` (NSF reversal).
- `post-invoice` refuses `void` and `unpost` once `tax_invoice_issued_at` is set (2026-12-07), and refuses to post
  VAT dated before `vat_registered_from`.
- `post-credit-note`: `post` / `void`. Tax recomputed at credit date. Capped at invoice outstanding. Refuses VAT
  before `vat_registered_from`, and refuses when the credit notes against an invoice would reverse more VAT at a rate
  than the invoice charged at that rate (skipped for pre-tax-engine invoices with no ledger rows).
- **Void / unpost = reversal model** (2026-12-06, see 00-platform): invoice `void`/`unpost`, credit-note `void` and
  receipt `void` keep the original JE `posted`, post the mirrored reversal, then `markReversed()` links it
  (`_shared/journalVoid.ts`); a failed lines insert or link runs `discardReversal()`. They no longer void the original,
  so a receipt cleared in a completed bank reconciliation **can** be voided: the original stays cleared and the
  reversal shows on the next statement. Live-JE lookups (void, unpost, post idempotency) filter `reversed_by IS NULL`.
  Before this, void + reversal undid each document twice: unpost + re-post left AR at new total − old total.
- `ar-write-off`: PROVISION / WRITE_OFF (IFRS 9).
- `send-invoice-email` (Resend, attachments re-signed 30 days) + `resend-webhook` (delivery status).
- `generate-recurring-invoices` (cron, currently broken, see 00-platform), `invoice-due-reminders` → in-DB `run_invoice_due_reminders()`.
- RPCs: `next_invoice_serial`, `cancel_invoice_serial`, `invoice_next_numbers`, `set_invoice_next_number`,
  `delete_invoice_number_row/series`, `next_quote_number`, `next_credit_note_number`, `next_receipt_number`,
  `issue_invoice_receipt`, `issue_tax_invoice` (see 09-tax), `approve_credit_note`, `ar_aging_report`, `ar_reconciliation_check`,
  `get_customer_statement`, `fx_rate`, `revalue_ar_fx`.
- Approvals: `invoice_approval_plan`, `eligible_step_approvers`, `approve_invoice`, `resubmit_invoice`,
  `add_invoice_approval_comment`, `invoice_approval_queue` (per-row `can_act`/`block_reason`). Trigger `trg_invoice_approval`.
  Policy JSON in `account_settings.invoice_approval_workflow` (ordered levels). Legacy tiers are read as one level.

## Posting rules
- Invoice: Dr AR (total, customer) / Cr revenue per line account / Cr tax payable per code.
- Receipt: Dr Bank (net) + Dr WHT receivable / Cr AR (+ Cr Customer Advances for overpayment). Deposit-funded: Dr Customer Advances instead of Bank.
- Credit note: Dr revenue per line + Dr output tax / Cr AR.
- Write-off: provision Dr Bad Debt / Cr Allowance, then write-off Dr Allowance / Cr AR.

## Invariants & traps
- Posted invoice edit = unpost → edit → repost, never in-place. Refused if paid/allocated/credited or period closed.
  `block_posted_invoice_edits` fires only when OLD and NEW are both `posted`. A changed total re-enters approval.
- **An issued tax invoice locks the invoice.** Once `tax_invoice_issued_at` is set, the invoice can't be unposted,
  voided, deleted or edited (number, customer, dates, amounts, currency/fx, place/mode of payment, notes), and its
  lines can't change. Correct it with a VAT credit note (or a supplementary invoice for an increase). Enforced by
  `trg_guard_issued_tax_invoice` + `trg_guard_issued_tax_invoice_items` (DB), `post-invoice`, and the UI
  (Invoices menu, CreateInvoice edit load, bulk void). A tenant purge must `set_config('finthera.purge_tenant','on',true)`
  to delete issued invoices — `hard_delete_tenant` (not live) doesn't yet.
- Tamper guard on `approval_step`/`approvals_count`: scripts must `set_config('app.invoice_approving','1',true)`.
- Serial/tax logic for manual invoices lives in `CreateInvoice.tsx`, so the agent can't create invoices yet.
- Invoice HTML (`invoice-designer/renderInvoice.ts`) escapes data AND style values (`styleVal()`). Keep it that way.
- Statutory VAT tax invoice: `TaxInvoiceDocument`, `taxInvoicePdf.ts`, `taxInvoiceData.ts`, `gazetteFormat.ts` (MM/DD/YYYY).
  VAT credit note: `vatCreditNote.ts` ("VAT Credit Note (PDF)" on `/sales/credit-notes`). Both menus show only for
  VAT-registered tenants. Gazette rules: 09-tax.md "Statutory VAT tax invoice".
- Lib: `invoicePdf`, `invoiceDownload`, `invoiceShare`, `receiptPdf`, `quotePdf`, `statementPdf`, `lineDiscount`,
  `paymentTerms`, `paymentMethods`, `paidStamp`, `numberToWords`.

## Open issues (verify)
Recurring-invoice cron dead. Manual JE customer tags not in SOA/recon.
- Void / unpost flows are multi-step service-role writes, not atomic. The JE reversal + link is rolled back on
  failure, but later steps (tax mirror rows, AR rows, deposits, document status) can still fail
  half-way. Their errors are mostly unchecked (e.g. `reverse_tax_transactions` only logs). Fix: one RPC per flow.
- **Invoice void doesn't close the AR subledger** (found 2026-12-06, not fixed): `post-invoice` void reverses the GL
  but leaves the `ar_transactions` INVOICE row open, and it doesn't refuse when a credit note is applied. Live examples:
  26AUG_CHAW_00076 (Chawin, 18,500 still OPEN) and 26AUG_BR1_1 (TRISH, credit note 58,308 applied, 10,290 outstanding).
  These are the AR GL ≠ subledger variances that remain after the reversal data fix.
- Reversal model: post-invoice **v7**, post-credit-note **v7**, post-payment-received **v5** deployed 2026-12-06.
  Live API test (scratch tenant, purged): post → unpost → edit → re-post (AR = new total) → receipt → reconcile →
  void reconciled receipt (bank nets 0, line stays cleared) → void invoice (AR and Sales 0). All passed.
- (Superseded by v7/v7/v5 above) `post-invoice` / `post-credit-note` were deployed as v6 and `post-payment-received` as v4 earlier on 2026-12-06. v4 also shipped
  the previously undeployed `assertTenantAccounts` body-account check. The deployed post-invoice matched HEAD
  beforehand, so the old "approval chain redeploy pending (2026-08)" note is resolved.
