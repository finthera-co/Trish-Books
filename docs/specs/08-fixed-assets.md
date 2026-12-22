# 08 — Fixed assets

Purpose: asset register (IAS 16), categories, depreciation runs, disposals, and adopting PP&E already in the GL.

## Routes & pages
`/assets/register` AssetRegister · `/assets/new`, `/assets/:id/edit` AssetForm · `/assets/:id` AssetDetail ·
`/assets/categories` AssetCategories (+ `asset-categories/AssetCategoryDialog`) · `/assets/depreciation` DepreciationRun ·
`/assets/adopt` AssetAdoption.

## Data model
`fixed_assets` (`source_journal_line_id` unique = adoption idempotency, `is_depreciable`), `asset_categories`
(cost / accumulated-depreciation / expense accounts, life, method), `asset_depreciation`, `asset_disposals`,
`asset_subledger`. `journal_lines.asset_id` links GL lines to assets.

## Server surface
- Edge fn `post-asset-transaction` (1k L): acquisition (Dr asset / Cr payment), disposal, per-asset depreciation.
  Doesn't scale past a few dozen assets for depreciation.
- RPCs (granted to authenticated): `post_depreciation_period(p_period)` posts **one JE per month** with a line pair per
  asset (`useRunDepreciation` uses this). `analyze_coa_assets(through)` dry run, `adopt_coa_assets(through, post_dep)`.
- `asset_reconciliation_check`, `calculate_gl_balance_for_account`. `fs_link_depreciation_account` maps new
  depreciation expense ledgers into SOCI.

## Rules
- Adoption posts NO acquisition JE (cost already in GL). It attaches the asset to the existing debit and posts catch-up depreciation only.
- Land: `is_depreciable=false`, life 0, no schedule.
- Depreciation: Dr depreciation expense / Cr accumulated depreciation (contra-asset, `is_contra`).
- Internal definer helpers that take a tenant id are revoked from PUBLIC/anon/authenticated/service_role explicitly.

## Client
Hooks `useFixedAssets`, `useAssetCategories`, `useAssetAdoption`, `useSubledger`. Lib `depreciation.ts`, `ppeSchedule.ts`,
`postingEngine.ts`.

## Status
Adoption not yet run on live data as of 2026-08 (user action: "Build register & post depreciation").
