# 04 — Purchases & Accounts Payable (+ Expenses)

Purpose: vendors, supplier bills, bill payments with WHT, vendor credits/refunds, recurring bills, AP aging.

## Routes & pages
| Route | Page |
|---|---|
| `/accounting/vendors[/:id]` | `VendorsPage.tsx`, `VendorDetail.tsx` |
| `/accounting/bills`, `/bills/new`, `/bills/:id` | `BillsPage.tsx`, `EnterBill.tsx` (1.6k L) |
| `/accounting/pay-bills` | `PayBillsPage.tsx` (+ `ap/PayBillsDialog`) |
| `/accounting/recurring-bills` | `RecurringBills.tsx` |
| `/accounting/ap-aging` | `APAgingReport.tsx` |
| `/expenses/tracker` | `Expenses.tsx` (`expenses`, `expense_categories`, `approve_expense`) |

## Data model
`vendors`, `supplier_accounts`, `supplier_bills`, `supplier_bill_lines`, `bill_attachments`, `bill_payments`,
`bill_payment_allocations`, `vendor_credit_notes`, `vendor_refunds`, `ap_transactions` (canonical), `ap_subledger`
(legacy mirror), `ap_fx_revaluations`, `wht_rules`, `recurring_bill_templates`, `recurring_bill_template_lines`.

## Server surface
RPCs (posting is SQL-side, not edge fns): `post_supplier_bill`, `void_supplier_bill`, `record_bill_payment`,
`void_bill_payment`, `record_vendor_refund`, `void_vendor_refund` (the three voids + `void_supplier_bill` keep the
original JE posted and set `reversed_by` → the reversal since 2026-12-06; they used to void it too), `generate_wht_certificate_no`,
`ap_aging_report`, `ap_reconciliation_check` (uses `account_settings.ap_account_id` + `control_account_type='VENDOR'`
+ subtype `Accounts Payable`. Never match by code/ILIKE), `fx_rate`, `revalue_ap_fx`, `generate_recurring_bills`
(+ `generate-recurring-bills` edge fn wrapper. Cron 401s, so "Run now" is the working path).

## Client surface
Hooks `useAPModule.ts` (main), `useProcurement.ts`, `useRecurringBills.ts`. Components `ap/*`.
Lib `billStatus.ts`. EnterBill also accepts `location.state.agentBill` (bookkeeping agent pre-fill → `complete_agent_proposal`).

## Posting rules
Bill: Dr expense/asset per line (+ Dr input tax) / Cr AP (vendor-tagged).
Payment: Dr AP / Cr Bank (+ Cr WHT payable when WHT applies, certificate number generated).
Vendor credit: reverse of bill. Refund: Dr Bank / Cr AP.

## Invariants & traps
- Follow `assert_tenant_access` + `users.id` author pattern in every new posting RPC.
- Bill line accounts may be parent accounts (posting allowed). Don't filter pickers by `is_postable`.

- `record_bill_payment` (atomic, `20260821070000`): WHT is LKR-only, and WHT + FX settlement on one payment
  is rejected. WHT certificate numbers are issued inside the RPC from a counter (old COUNT(*)+1 race fixed).

## How to extend
Inventory/GRN (`post_grn`, purchase orders) exist in early migrations but have no routed UI. Check the
live schema before building on them.
