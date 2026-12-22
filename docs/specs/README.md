# Module specs

One spec per module. A build session reads `00-platform.md` and the module's spec, then
only the source files it is about to change.

| # | Spec | Routes | Covers |
|---|------|--------|--------|
| 00 | [platform](00-platform.md) | — | Stack, tenancy/RLS, RPC + edge fn conventions, dates, perf traps, deploy |
| 01 | [accounting-core](01-accounting-core.md) | `/accounting/*` (GL side) | COA, journal entries, ledger, trial balance, fiscal periods, opening balances/OBE, GL verify |
| 02 | [financial-reporting](02-financial-reporting.md) | `/reports/financial`, `/accounting/statement-mapping` | fs_* statement engine: SOCI, SFP, CF, SOCE, exports |
| 03 | [sales-ar](03-sales-ar.md) | `/sales/*`, AR pages under `/accounting` | Invoices, approvals, receipts, credit notes, quotes, customers, recurring, deposits, products, FX, AR aging |
| 04 | [purchases-ap](04-purchases-ap.md) | `/accounting/vendors\|bills\|pay-bills\|recurring-bills\|ap-aging`, `/expenses` | Vendors, bills, bill payments, vendor credits/refunds, WHT, expenses |
| 05 | [banking](05-banking.md) | `/banking/*` (minus petty cash), `/checks/*` | Bank accounts, statement import, suspense, reconciliation, checks |
| 06 | [petty-cash](06-petty-cash.md) | `/banking/petty-cash/*` | Imprest funds, vouchers, replenishments, counts, Excel import |
| 07 | ~~payroll-hr~~ | — | **Removed 2026-12-06** (frontend only). See "Removed modules" in 00-platform |
| 08 | [fixed-assets](08-fixed-assets.md) | `/assets/*` | Register, categories, depreciation, disposals, COA adoption |
| 09 | [tax](09-tax.md) | `/reports/tax`, `/settings/tax` | Tax codes/groups, VAT/SSCL/WHT, periods, returns, remittances |
| 10 | [budgets](10-budgets.md) | `/reports/budgets`, `/reports/budget-vs-actual` | Budgets, controls, budget-vs-actual, budget triggers |
| 11 | [ai-and-forecasting](11-ai-and-forecasting.md) | `/accounting/bookkeeper`, `/reports/analyst\|anomalies\|forecasting` | Bookkeeping agent, financial analyst, anomalies, insights, forecasts |
| 12 | [admin-and-tenancy](12-admin-and-tenancy.md) | `/admin/*`, `/settings/*`, `/signup`, `/profile`, `/home` | Tenants, signup queue, users/roles, MFA, settings, storage quota, shell/nav |

## Spec template (use for new modules)

```
# <Module>
Purpose: one paragraph.
## Routes & pages
## Data model (tables, key columns, constraints)
## Server surface (RPCs, edge fns, triggers, cron)
## Client surface (hooks, components, lib)
## Posting rules (Dr/Cr per event), if the module touches the GL
## Invariants & traps
## Open issues / status (dated)
## How to extend
```

## Maintenance rule

Every commit that changes a module's tables, RPCs, edge fns, routes or posting logic
updates that spec. Statuses like "not deployed" are dated, so verify them before relying on them.
