# 11 — AI agents, anomalies, insights, forecasting

## Bookkeeping agent: `/accounting/bookkeeper` (`BookkeepingAgent.tsx`)
- Edge fn `bookkeeping-agent`. Tools in `_shared/bookkeepingTools.ts`. Migration `20261104100000_bookkeeping_agent_proposals.sql`.
- The agent never writes ledger tables. `propose_*` tools insert pending rows in `agent_proposals`.
  Approval runs on the approver's session (`useAgentProposals.ts`):
  `clear_suspense` → `clear_suspense_lines` RPC. `journal_entry` → `validate-journal-entry`.
  `supplier_bill` → opens EnterBill with `location.state.agentBill`, whose save calls `complete_agent_proposal`.
- Status only moves through claim/complete/fail/reject RPCs (no UPDATE policy).
- Conversations: `analyst_conversations` (`agent` = 'analyst' | 'bookkeeper') + `analyst_messages`. UI `analyst/AgentMessage`.
- Why proposals instead of draft JEs: JE insert triggers fire, and there's no safe draft state.
- Not supported: invoices (serial/tax logic is in `CreateInvoice.tsx`). No end-to-end real-user run yet (2026-11).

## Financial analyst: `/reports/analyst` (`FinancialAnalyst.tsx`)
Edge fn `financial-analyst` with `_shared/analystTools.ts` (calls `rpc_fs_statement`, `rpc_trial_balance`, aging,
`account_ledger_page`, `analyst_search`…). RAG index: `analyst-reindex` → `analyst_documents`, `analyst_index_queue`,
`_shared/embeddings.ts`. Hook `useFinancialAnalyst` (`analyst_index_status`).

## Anomalies & insights
`/reports/anomalies` AnomalyDashboard. Edge fn `detect-anomalies` → `anomalies`. `generate-insights` → `insights`
(dashboard `InsightsPanel`). Both read `transactions`, `daily_balances`, `monthly_financials` (fed by `sync_journal_to_transactions`).

## Forecasting: `/reports/forecasting` (`ForecastDashboard.tsx`)
Edge fns `forecast-cashflow` (uses `get_category_time_series`), `forecast-backtest`, `forecast-validation`,
`forecast-insights` (broken on `LOVABLE_API_KEY`, not redeployed), `simulate-scenario`. Tables `financial_forecasts`,
`cashflow_forecast`, `forecast_runs`, `forecast_jobs` (Super Admin read only), `forecast_accuracy`, `forecast_validations`,
`scenario_models`. Hooks `useCashflowForecast`, `useForecastQuality`, `useScenarios`.
Daily cron is dead (wrong project ref + missing vault secret), so forecasts only appear when invoked manually.

## Rules for any new agent tool
Read tools call existing RPCs on the user JWT (RLS applies). Write tools only create proposals. Approval reuses the
module's normal posting path. Rate-limit every agent route.
