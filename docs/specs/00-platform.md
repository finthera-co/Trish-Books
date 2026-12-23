# 00 — Platform (cross-cutting rules every module inherits)

## Stack & layout
- `src/pages/*` route components.
- `src/hooks/use*.ts` all data access (TanStack Query). `src/hooks/useData.ts` (1.7k lines)
  is the legacy grab-bag: accounts, journals, customers, invoices, products, users. Grep it, don't read it whole.
- `src/lib/*` pure logic: PDF builders, exports, validation, engines (tax, posting).
- `src/components/<module>/*` module components; `src/components/ui/*` shadcn primitives; `shared/` pickers.
- `src/config/modules.ts` holds `MODULE_CONFIGS` (sidebar/nav per module). Routes live in `src/App.tsx`.
- `supabase/migrations/*` (385+ files) · `supabase/functions/<fn>/index.ts` · `supabase/functions/_shared/*`
  (cors, rate-limit, validate, taxEngine, bankCategorization, analyst/bookkeeping tools).
- Generated types `src/integrations/supabase/types.ts` are often stale. New columns/RPCs may need `as any`.

## Tenancy & security
- Every business table has `tenant_id`. RLS helpers: `get_user_tenant_id()`, `is_super_admin()`,
  `get_user_role_name()`, `get_user_employee_id()`. These 4 are the only definer fns anon may execute.
- Roles: Super Admin (platform), **Primary Admin** (provisioned tenant owner), Company Admin, Accountant,
  Employee, … Any role-array policy MUST include `'Primary Admin'`. Several old ones forgot it, and
  `users` "Company admins can manage tenant users" is still gapped.
- Employee role is excluded from broad tenant policies (`AND get_user_role_name() <> 'Employee'`) and
  gets self-scoped policies via `get_user_employee_id()`. The employee portal and Payroll & HR UI were
  removed 2026-12-06 (see "Removed modules" below), so Employee-role logins now get `NoWorkspaceAccess`.
- New SECURITY DEFINER fn taking a tenant id → `PERFORM public.assert_tenant_access(p_tenant_id)`.
  Default privileges no longer grant EXECUTE to anon/PUBLIC. A new RLS helper used in a `TO public`
  policy needs an explicit `GRANT EXECUTE … TO anon`.
- `REVOKE ALL` + a SELECT policy gives a dead policy. RLS narrows grants and cannot create them.
- RLS filters silently. Test with row counts, not by expecting an error. PostgREST returns success on a
  0-row UPDATE, so writes that must land should `.select("id")` and assert a row came back.
- Never add a self-UPDATE policy on `users` (it would let users rewrite their own role/tenant). Use `update_my_profile` RPC.
- Sensitive uploads go to a private bucket under `<tenant_id>/…`, read via `useSignedUrl`.
  Never `getPublicUrl`. Only `invoice-assets` (logos) is public.
- CSP is defined twice and the two must match: `vercel.json` (Vercel) and `public/_headers` (Cloudflare Worker, see `wrangler.jsonc`). Both hardcode the Supabase origin, so update both when adding external origins. The `SITE_URL` edge-fn secret must equal the live frontend origin, or `review-signup-request` rejects approvals.

## RPC conventions
- Author FKs (`created_by`, `approved_by`, `voided_by`) → `SELECT id INTO v_user FROM users WHERE auth_user_id = auth.uid()`.
- `RETURNS TABLE` column names shadow columns inside plpgsql. Alias every CTE and qualify every
  column, or you get `42702 ambiguous` at run time (not at CREATE).
- STABLE rpc ⇒ PostgREST read-only txn ⇒ any nested write/`CREATE TEMP TABLE` fails. Avoid temp
  tables in browser-called RPCs (use jsonb locals). `CREATE OR REPLACE` resets volatility.
- Literal multiplication that can exceed int4: `1024::bigint*1024*…`.
- Per-tenant sequences: `next_tenant_number(tenant_id, '<key>')` (concurrency-safe). Legacy
  `MAX()+1` triggers exist; don't copy them.
- Verify with the probe harness: `BEGIN; … SET LOCAL role authenticated; set_config('request.jwt.claims',
  '{"sub":"<auth_user_id>","role":"authenticated"}', true); … insert results into temp probe table;
  SELECT …; ROLLBACK;`. Add `SET TRANSACTION READ ONLY` for STABLE rpcs.

## Edge functions
- Client calls ONLY via `invokeEdgeFunction(name, body)` (`src/lib/edgeFunction.ts`). It unwraps error
  bodies and throws `RateLimitError` / `EdgeFunctionError`.
- Rate limits: `_shared/rate-limit.ts` (`RATE_LIMITS` map + `enforceRateLimit`). Declaring a rule does
  nothing until the fn calls `enforceRateLimit`. Service-role fns resolve `users.id` from the JWT to key
  the limiter. Never key on a body-supplied tenant_id. Machine paths (cron, `isSystem`) bypass.
  **Pass `enforceRateLimit` a service-role client.** `consume_rate_limit` is not executable by `authenticated`,
  and the helper fails open on an RPC error, so a fn that passes its caller-JWT client has no limit at all and
  logs only a console error (`match-transactions` ran like that until v6, 2026-12-21).
- Service-role fns bypass RLS, so they must verify every body-supplied id belongs to the caller's tenant.
- CORS + exposed headers: `_shared/cors.ts`.

## Journal / GL invariants (shared by every posting module)
- `journal_entries` (header) + `journal_lines` (`numeric(14,2)` debit/credit, `account_id`, optional
  `customer_id`/`vendor_id`/`cost_center_id`/`asset_id`, denormalised `tenant_id`).
- No drafts in practice: entries are posted or voided.
- **Reversal model** (2026-12-06, `20261206190000_reversal_model`): undoing a posted document = the original
  **stays `posted`** and gets `journal_entries.reversed_by` → the reversal; the reversal is a posted mirrored JE
  with `reversal_of` → the original. Reports count both, so the pair nets to zero. **Never void *and* reverse**:
  every report filters `status='posted' AND voided_at IS NULL`, so a voided original plus a posted reversal undoes
  the document twice. A plain void (no reversal) is only for manual entries (`unvoid_journal_entry` restores it).
  Lookups of a document's *live* entry must add `reversed_by IS NULL` (a re-posted invoice has two posted
  `invoice` JEs). Edge fns use `_shared/journalVoid.ts`: insert the reversal header + lines, then
  `markReversed(orig, rev)` (fails unless exactly one live posted original was linked); on any failure
  `discardReversal(rev, orig?)` deletes the partial reversal and unlinks. RPCs (`void_supplier_bill`,
  `void_bill_payment`, `void_vendor_refund`, `void_tax_remittance`, `rpc_void_payroll_run`, `void_check`) set
  `reversed_by` instead of voiding. `void_bank_statement_batch`, `revalue_ar_fx`, the manual "Reverse" on Journal
  Entries and the petty-cash import revert already worked this way. Petty-cash voucher reversal (`reverse_pcv`) and the
  import revert set `reversed_by` since 2026-12-23. Before that, the client-side voucher reversal and the revert left it null.
  The migration was applied with `supabase db query --file` (not `apply_migration`); it was recorded in
  `supabase_migrations.schema_migrations` by hand on 2026-12-21 (with the data fix), after checking its objects are live. Data fix `20261206200000_reversal_model_data_fix` (restores 13 voided+reversed
  invoice originals in 3 tenants) was applied 2026-12-06 the same way (approved): 13 restored with an `audit_logs` row
  each ("Journal Restored (reversal model fix)"), 0 voided+reversed pairs left, Dr−Cr 0.00 in every tenant. Remaining
  AR GL ≠ subledger variances (Chawin 18,500, TRISH 68,598) are the separate invoice-void subledger bug (03-sales-ar).
- `idx_je_unique_source`: UNIQUE `(source_type, source_id)` WHERE `status <> 'voided' AND source_type <>
  'invoice_reversal' AND reversed_by IS NULL`. Reversed originals drop out, which is what lets an unposted invoice
  be posted again. A bulk feature producing N entries needs N distinct source ids.
- Insert triggers: budget enforcement (`enforce_budget_on_journal_line`, per line, so bulk paths set
  `app.bank_import_bulk` / `app.pc_import_bulk`), `sync_journal_to_transactions`, closed-period guard.
- **Parent accounts accept postings** (QuickBooks parity, 2026-12-01). `is_postable` only means "has no
  children" and is used to *prefer* leaves in auto-matching. Never use it to block posting or filter pickers.
- No year-end closing entries. P&L balances accumulate forever, and reports compensate.
- **Reconciled GL rows are frozen** (2026-12-06). A journal line cleared in a `reconciled` bank
  reconciliation cannot be edited (debit/credit/account/entry) or deleted (`trg_guard_reconciled_journal_line`),
  and its entry cannot leave `posted` (`trg_guard_reconciled_journal_entry`, fires on `UPDATE OF status` only), so
  plain voids raise `RECON_ENTRY_RECONCILED`. No session flag (`app.bank_import_bulk` etc.) skips it. Every void
  path must check the update's error; undo the reconciliation (latest only) to void such an entry. **Reversing**
  one is allowed: setting `reversed_by` doesn't touch status or lines, the original stays cleared, and the
  reversal's bank line appears on the next statement. RPC `journal_entry_reconciled_in(je) → date|null` tells a
  UI whether an entry is reconciled. Lines in an *in-progress* reconciliation can still be voided, but their
  RESTRICT FKs block deleting them until it is discarded.
- Account types (`src/lib/accountTypes.ts`): Asset, Liability, Equity, Income, Cost of Goods Sold,
  Expense, Other Income, Other Expense. Normal side via `getNormalBalance(type, isContra)` /
  `netAccountBalance()` in `src/lib/accountBalances.ts`.

## Scale & performance traps (tenant with ~35k JEs / 70k lines exists)
- PostgREST `max_rows` = 100000 truncates ANY set read (incl. RPC) silently. Page loops must advance by
  `page.length`, not assume `< limit` means the end.
- Never fetch the whole journal table. Use keyset RPCs (`list_journal_entries`, `account_ledger_page`) and
  aggregates (`gl_account_balances`, `gl_monthly_account_movements`). No OFFSET on growing tables.
- RLS helper unwrapped = per-row eval. Write `tenant_id = (SELECT get_user_tenant_id())`. ~300 policies
  are still unwrapped. Fix any you touch on a hot table.
- RLS `OR is_super_admin()` defeats tenant-leading indexes, so index sort keys without a tenant prefix.
- Measure as `authenticated` with JWT claims, never as the default `db query` role (bypasses RLS).
- `authenticated` has ~8s statement_timeout, so long jobs run as service_role from an edge fn.
- Don't drag wide text columns through window functions (narrow CTE, join back).

## UI conventions
- Dates: `formatDate`, `formatDateTime`, `formatMonth`… from `@/lib/format`. Never `toLocaleDateString`.
  ISO for storage/inputs. Carve-outs: `gazetteFormat.ts` (MM/DD/YYYY, statutory VAT tax invoice + VAT credit note), designer per-template format.
- Money: `src/lib/currency.ts`. Account pickers: `components/shared/AccountCombobox|AccountSelector`.
- Exports: `reportExcel.ts`, `reportPdf.ts`, `pdfTheme.ts`, `csvExport.ts`. Exports log to `audit_logs`.
- Shell: `AppLayout` + `GlobalTopNav` + `NavRail` flyout (⌘B), `ModuleDashboard` per module, `WindowManager`.

## Cron (status 2026-11 — verify)
Vault secret `service_role_key` is missing, so every cron→edge-fn HTTP call 401s (check `net._http_response`,
not `cron.job_run_details`). Forecast and recurring-invoices jobs also target the dead ref. Invoice
reminders were moved in-DB (`run_invoice_due_reminders()`) and work. Prefer in-DB SQL fns for new cron work.

## Removed modules
**Payroll & HR + employee self-service portal (`/payroll/*`, `/me/*`, `/settings/payroll-gl-mapping`)
were removed from the frontend on 2026-12-06. Code only: the database was left intact.** Still present server-side:
- Tables and data: `employees`, `payroll_*`, `attendance_*`, `leave_*`, `field_visits`, `employee_loans`,
  `gratuity_*`, `bonus_*`, `apit_*`, etc. RPCs (`field_check_in`, `approve_leave_request`, `rpc_*payroll*`…).
- Trigger `trg_ensure_employee_profile` on `users` still creates an `employees` row for every new user **until
  `supabase/migrations/20261206120000_stop_auto_employee_profile.sql` is applied** (written, apply was declined
  2026-12-06). It drops only the trigger. The function is kept. Tenant triggers `trg_tenant_seed_leave_types` /
  `trg_tenant_seed_payroll_engine` still seed HR config for new tenants (harmless, unused).
- Edge fns `provision-employee`, `simulate-payroll`, `post-payroll-gl`: source + rate-limit entries deleted from the
  repo, but **still deployed** (ACTIVE) until removed in the Supabase dashboard / `supabase functions delete`.
- `account_settings.wages_expense_account_id` / `payroll_clearing_account_id`. `get_account_settings_completeness`
  still lists them, and `useAccountSettingsCompleteness` filters them out client-side.
- Historical payroll JEs and APIT `tax_transactions` remain in the GL/tax ledger (they show as journal entries).
- Marketing copy, payroll pricing (`PAYROLL_CORE/ADDONS`), the Payroll Suite and Everything bundles were removed from
  Landing / PlanRequest / Login.
- Old links redirect: `/payroll/*` and `/me/*` → `/home`, `/settings/payroll-gl-mapping` → `/settings/account-mapping`
  (stored notifications still carry those links). The Users page role picker hides the `Employee` role.
- `weekly-csv-export` still exports the legacy `payroll_records` table (existing data only).
To restore, recover the pages, hooks, components and `lib/payrollRuleEngine.ts` from git history before this date.
