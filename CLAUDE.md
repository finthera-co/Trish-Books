# Finthera — agent instructions

Multi-tenant accounting SaaS (QuickBooks-style). React + Vite + TS + shadcn/ui on the
front, Supabase (Postgres + RLS + RPCs + Deno edge functions) on the back.

## Read the spec first, not the code

Before building or changing anything, open **`docs/specs/README.md`**, find the module,
and read **its spec plus `docs/specs/00-platform.md`**. The specs list every route, page,
hook, table, RPC and edge function for the module, along with its posting rules and known traps.
Open source files only for the exact pieces you are changing. Do not sweep the codebase
to "understand the module": the spec exists so you don't have to.

After a change that alters a module's surface (new table, RPC, edge fn, route, posting
rule, or a trap you discovered), **update that module's spec in the same commit.** A
stale spec is worse than none.

## Commands

- Typecheck: `npx tsc -p tsconfig.app.json --noEmit`. Plain `tsc --noEmit` checks zero
  files. A ~35–40 error baseline already exists, so diff your touched files against it.
- Tests: `npm test` (vitest). Build: `npm run build`.
- Supabase project ref: **`nvelymrdytmoxfokxnka`**. `qaxfmvbrqypdipwokkje` is DEAD, never use it.
- Apply migrations through the Supabase MCP `apply_migration`. Local migration history has
  diverged from remote, so `db push` is unreliable.
- Deploy edge fns: `npx supabase functions deploy <fn> --project-ref nvelymrdytmoxfokxnka --use-api`.
- Regenerate types: `npx supabase gen types typescript --linked > src/integrations/supabase/types.ts`.

## Non-negotiables (details in 00-platform.md)

- Every display date goes through `src/lib/format.ts` (DD/MM/YYYY). Storage stays ISO.
- Edge functions are called only via `invokeEdgeFunction()` (`src/lib/edgeFunction.ts`).
- Account types are `Income` / `Cost of Goods Sold`. "Revenue" and "COGS" match nothing.
- In RPCs, author columns use `users.id` resolved from `auth_user_id = auth.uid()`, never `auth.uid()`.
- New SECURITY DEFINER fns taking a tenant id must `PERFORM assert_tenant_access(p_tenant_id)`.
- After pushing an RPC, *call it* while impersonating a tenant user. DDL dry-runs miss runtime errors.
