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

How it works (2026-12-07):
- **Data.** `tax_codes.vat_treatment` (`standard` | `zero_rated` | `exempt`, output VAT only, NULL otherwise). It is set by
  `trg_tax_codes_vat_treatment` from the code/name (`VAT-EX`/"exempt" → exempt, `VAT0`/"zero rated" → zero_rated, else
  standard) unless given explicitly, so seeding and hand-made codes are covered. Backfilled for every tenant.
  `invoices.tax_invoice_issued_at`, `tax_invoice_issued_by` (FK `users.id`) and `tax_invoice_copy_count`.
- **RPC `issue_tax_invoice(p_invoice_id)`** (SECURITY DEFINER, VOLATILE, `assert_tenant_access`, authenticated only).
  The first call stamps issued_at/by. Later calls bump copy_count. It refuses draft/voided invoices and unregistered
  tenants, writes `audit_logs` ("Tax Invoice Issued" / "Tax Invoice Copy Issued"), and returns `{is_copy, copy_no, issued_at}`.
- **Lock.** See 03-sales-ar Invariants. `trg_guard_issued_tax_invoice` (invoices) + `trg_guard_issued_tax_invoice_items`.
- **Loader `loadTaxInvoice`** (`taxInvoiceData.ts`) gates, in order: not draft/voided → `loadSupplier` (VAT registered,
  supply date ≥ `vat_registered_from`, 9-digit supplier TIN) → `purchaserParty` (9-digit purchaser TIN, mandatory) →
  `gazetteSerialError` (only for invoices dated ≥ 2026-10-01) → figures reconcile → `supplyLinesError`. The last one
  refuses exempt lines and lines with no VAT code (via own code, group members or ledger rows); zero-rated is allowed.
  Loading never issues. `issue.kind` is `preview` (never issued) or `view`.
- **Issue = download.** `downloadTaxInvoicePdf` loads (all checks) → `issueTaxInvoice` (RPC) → PDF. The first download is
  the original (unmarked). Later downloads print "COPY" beside the title and "Copy n — original issued MM/DD/YYYY" in
  every page footer, with a file name suffix of `-copy-n`. The on-screen view shows "PREVIEW — NOT ISSUED" before the first
  issue, and the original issue date after.
- **VAT credit note** (`vatCreditNote.ts`). From a posted `ar_credit_notes` row linked to an invoice whose tax invoice was
  issued. It shows the original tax invoice no. and date, supplier/purchaser TIN, reason, lines excl. VAT, VAT credited per
  rate and total, from the credit note's own (negative) ledger rows flipped positive through `computeTaxInvoiceFigures`.
  It refuses unlinked, unposted or unitemised credit notes, exempt or untaxed lines, and VAT per rate going below zero
  across all credit notes on the invoice. Credit notes carry no issue record/lock yet.
- **Upward corrections:** there is no debit-note document. Raise a new invoice whose notes say "Supplementary to tax invoice <no>".
- **TIN entry:** Customers page, Quick customer dialog and Tax Profile validate 9 digits. The Tax Profile requires a TIN when
  VAT registered. Existing data was not migrated: 1 customer TIN is malformed and 97 customers have none (2026-12-07).
- **Gating:** "View Tax Invoice" / "Tax Invoice (issue|copy PDF)" and "VAT Credit Note (PDF)" render only when
  `tenant_tax_profiles.is_vat_registered`. They are disabled on draft/voided invoices.

### Status (2026-12-07)
- Done: all six audit items (issuance record + lock + COPY; VAT credit note; exempt/untaxed refusal; TIN validation;
  registration date at posting in `post-invoice` and `post-credit-note`, recurring posts through `post-invoice`;
  menu gating), plus the serial check at render.
- DB migration `20261207100000_tax_invoice_issuance_and_vat_treatment` applied via the SQL editor (not recorded in the
  migration history). The RPC and lock were verified by calling them as an `authenticated` tenant user in a
  rolled-back block: original → copy 1, and unpost/void/line edit/clearing the issue are refused.
- Edge fns deployed 2026-12-21: `post-invoice` **v8**, `post-credit-note` **v8** (both boot-checked). The lock and
  registration-date paths were not exercised end-to-end via the fn (no VAT-registered tenant has live invoices).

### Open issues
- VAT credit note content is **not verified against the VAT Act No. 14 of 2002** (s.22 / IRD guidance). The field list
  mirrors the gazette tax invoice plus the original reference and reason.
- Credit notes have no issue record or lock: a VAT credit note can be voided after it is downloaded.
- No debit-note document type (see upward corrections above).
- `vat_treatment` has no UI selector in Tax Settings; new codes rely on the code/name rule.
- Never exercised on live data: as of 2026-12-07, no posted invoice belongs to a VAT-registered tenant.
