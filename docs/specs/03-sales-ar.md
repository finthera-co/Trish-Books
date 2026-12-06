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
`approval_step/_steps_total/_step_name`, currency, fx), `invoice_items`, `invoice_attachments` (private bucket path),
`invoice_templates`, `invoice_serial_register`, `invoice_receipts`, `invoice_emails`, `invoice_approval_history`,
`payments_received`, `payment_received_allocations`, `customer_deposits`, `deposit_applications`,
`ar_credit_notes`, `ar_credit_note_items`, `ar_transactions` (canonical AR subledger), `ar_subledger` (legacy mirror),
`ar_fx_revaluations`, `quotes`, `quote_items`, `recurring_invoices`, `recurring_invoice_items`, `products`, `taxes`.
**`invoices` has NO `amount_paid`/`balance_due`.** Both are computed (in `useInvoices`) from allocations
(excluding voided receipts) and credit notes.

## Server surface
- `post-invoice` edge fn: `post` (approval-gated, closed-period guard, tax recompute, serial) and `unpost`
  (void JE, reversal dated at the original date, reverse tax, delete AR rows, back to draft). `isSystem` bypasses the rate limit.
- `post-payment-received`: `post` (multi-invoice allocation, WHT, realized FX, overpayment → deposit,
  deposit-funded, idempotent via `request_id`) / `void` (NSF reversal).
- `post-credit-note`: `post` / `void`. Tax recomputed at credit date. Capped at invoice outstanding.
- `ar-write-off`: PROVISION / WRITE_OFF (IFRS 9).
- `send-invoice-email` (Resend, attachments re-signed 30 days) + `resend-webhook` (delivery status).
- `generate-recurring-invoices` (cron, currently broken, see 00-platform), `invoice-due-reminders` → in-DB `run_invoice_due_reminders()`.
- RPCs: `next_invoice_serial`, `cancel_invoice_serial`, `invoice_next_numbers`, `set_invoice_next_number`,
  `delete_invoice_number_row/series`, `next_quote_number`, `next_credit_note_number`, `next_receipt_number`,
  `issue_invoice_receipt`, `approve_credit_note`, `ar_aging_report`, `ar_reconciliation_check`,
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
- Tamper guard on `approval_step`/`approvals_count`: scripts must `set_config('app.invoice_approving','1',true)`.
- Serial/tax logic for manual invoices lives in `CreateInvoice.tsx`, so the agent can't create invoices yet.
- Invoice HTML (`invoice-designer/renderInvoice.ts`) escapes data AND style values (`styleVal()`). Keep it that way.
- Statutory VAT tax invoice: `TaxInvoiceDocument`, `taxInvoicePdf.ts`, `taxInvoiceData.ts`, `gazetteFormat.ts` (MM/DD/YYYY).
- Lib: `invoicePdf`, `invoiceDownload`, `invoiceShare`, `receiptPdf`, `quotePdf`, `statementPdf`, `lineDiscount`,
  `paymentTerms`, `paymentMethods`, `paidStamp`, `numberToWords`.

## Open issues (verify)
`post-invoice` redeploy for approval chain (2026-08). Recurring-invoice cron dead. Manual JE customer tags not in SOA/recon.
