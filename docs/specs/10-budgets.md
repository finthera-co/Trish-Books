# 10 — Budgets

Purpose: budgets by account/department/period, live consumption, controls that warn or block on overspend.

## Routes & pages
`/reports/budgets` Budgets (+ `budgets/*`: create, line, hierarchy, dashboard, trend chart, warning banner) ·
`/reports/budget-vs-actual` BudgetVsActual.

## Data model
`budgets`, `budget_items`, `budget_transactions`, `budget_controls`, `departments`, `cost_centers`, `locations`
(dimensions, `useDimensions`, settings at `/settings/classes-locations`).

## Server surface
`calculate_budget_usage`, `budget_vs_actual`, `validate_voucher_budget`, `recalc_budget_consumption`.
Trigger `enforce_budget_on_journal_line` runs on **every journal line insert** and aggregates the whole account-period,
so bulk posters set `app.bank_import_bulk` or `app.pc_import_bulk` to skip it.

## Client
Hooks `useBudgets`, `useBudgetReporting`, `useDimensions`. Notifications are inserted for threshold breaches.

## Traps
Any new bulk-posting feature must set a bulk flag (or a new one) or it will be O(lines²).
