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
`taxInvoiceData.ts`, `taxInvoicePdf.ts`, `gazetteFormat.ts` (IRD Gazette 2481/22, MM/DD/YYYY; see "Statutory VAT tax invoice" below), `statutoryReturns.ts`.

## Invariants
- Never trust client tax totals. Servers recompute at the document's date rates.
- Closed or filed tax periods block posting into them.
- WHT on receipts → Dr WHT receivable. WHT on bill payments → Cr WHT payable + certificate number.

## Statutory VAT tax invoice (IRD Gazette 2481/22, Annexure I)
Source: Gazette 2481/22 (27 Mar 2026). Amendment 2500/106 (6 Aug 2026) only moved the effective date from
1 Jul to **1 Oct 2026**, so it is mandatory now. It rescinds the optional 2463/05 format. PDFs:
`ird.gov.lk/en/publications/Gazette_Documents/2026_2481-22_E.pdf`, `.../2026_2500_106_E.pdf`.

Rules the code must keep (verbatim from Annexure I):
- Title "TAX INVOICE", bold/highlighted (§1). Supplier top-left, purchaser top-right or below (§2, §3).
- Supplier TIN **and purchaser TIN** are 9-digit IRD TINs, both mandatory. Only telephone is optional (§2.1, §3.1).
- Serial `YYMMM_QQQQ_XXXXX`, underscore-separated, uppercase month, QQQQ 1–15 alphanumerics, XXXXX digits only,
  no spaces, ≤ 40 chars (§4.1(a)). Example `26JUL_BR03_1`. Produced by `next_invoice_serial`.
- Date of invoice / date of supply in **MM/DD/YYYY** (§4.1(b),(d)). This is why `gazetteFormat.ts` is the date carve-out.
- Values in LKR to 2 dp: value of supply excl. VAT, VAT, total incl. VAT. Amount in words optional (§4.1(g)).
- Mode of payment optional, from Cash / Bank Transfer / Cheque / Credit/Debit card / Mobile / Online Payment (§4.1(h)).
- **Only supplies subject to VAT** may appear (§4.2): exempt lines are not allowed, zero-rated lines are.
- Logo, extra rows and extra columns are permitted (§6.1–6.3). Asterisk = optional (§6.4).

Process: a tax invoice is not a separate document the user enters. It is the posted sales invoice, rendered in the
gazette format under the same number. The normal (designer-template) invoice stays. The tax invoice applies only to
VAT-registered tenants.

### Open issues (audit 2026-12-07)
1. No record that a tax invoice was issued. A posted invoice can be unposted, edited and re-posted, and a second,
   different tax invoice then comes out under the same serial. Needs: issuance record, unpost/void/edit block once
   issued, and re-downloads marked COPY.
2. No statutory VAT credit/debit note. Corrections to an issued tax invoice must go through a note that quotes the
   original tax invoice number, not through editing.
3. Exempt lines (`VAT-EX`) print as 0% bands, which breaks §4.2. `VAT-EX` and `VAT0` are both `tax_type='VAT'` at 0%
   and differ only by `code`; there is no `vat_treatment` column.
4. The purchaser TIN may be blank or malformed (97 customers have no TIN, 1 is invalid). Supplier TIN format isn't validated either.
5. `post-invoice` doesn't check `vat_registered_from`. VAT can post to the GL for a pre-registration date, and the tax invoice then refuses to print.
6. The Tax Invoice menu items show for tenants that aren't VAT-registered and fail on click.
Never exercised on live data: as of 2026-12-07, no posted invoice belongs to a VAT-registered tenant.
