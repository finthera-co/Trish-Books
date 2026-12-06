# 09 — Tax (Sri Lanka: VAT, SSCL, WHT)

Purpose: tax codes and groups, rates by effective date, the tax subledger, periods, returns, and remittances.

## Routes & pages
`/reports/tax` TaxCenter (`/tax` redirects here; tabs VAT, SSCL, WHT, Liabilities. The APIT tab was removed with payroll) · `/settings/tax` TaxSettings (900 L).

## Data model
`tenant_tax_profiles` (registration, VAT status), `tax_codes`, `tax_code_rates` (effective-dated), `tax_groups`,
`tax_group_members`, `tax_transactions` (subledger. `direction` output/input. Negative rows for reversals),
`tax_periods`, `tax_returns`, `tax_remittances`, `wht_rules`, `apit_schedules`, `apit_brackets`, legacy `taxes`, `tax_records`.

## Server surface
`generate_tax_periods`, `post_tax_remittance`, `void_tax_remittance` (reversal model since 2026-12-06: original JE stays
posted with `reversed_by`), `reverse_tax_transactions` (used by invoice
unpost / credit note / receipt void). Tax is recomputed server-side at the document date in `post-invoice`,
`post-credit-note`, `generate-recurring-invoices` via `_shared/taxEngine.ts`.

## Client
Hook `useTaxEngine.ts`. Lib `taxEngine.ts` (client mirror of `_shared/taxEngine.ts`, keep both in sync),
`taxInvoiceData.ts`, `taxInvoicePdf.ts`, `gazetteFormat.ts` (IRD Gazette 2481/22, MM/DD/YYYY), `statutoryReturns.ts`.

## Invariants
- Never trust client tax totals. Servers recompute at the document's date rates.
- Closed or filed tax periods block posting into them.
- WHT on receipts → Dr WHT receivable. WHT on bill payments → Cr WHT payable + certificate number.
