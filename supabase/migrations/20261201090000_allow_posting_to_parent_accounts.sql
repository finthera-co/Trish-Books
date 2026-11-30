-- Parent accounts accept postings — QuickBooks behaviour.
--
-- Until now an account with sub-accounts (is_postable = false, maintained by
-- trg_account_flip_parent_postable) rejected every journal line with
-- POSTING_VIOLATION. QuickBooks never blocks this: a parent with sub-accounts
-- can still be posted to, and reports show that amount as the parent's own
-- "<Parent> - Other" line beside its sub-accounts, inside the parent total.
--
-- is_postable is KEPT, but its meaning narrows to "this account is a header
-- (has sub-accounts)". It still drives report layout and lets auto-matching /
-- auto-creation prefer leaf accounts. It no longer blocks anything.
--
--   1. Drop every hard block on posting to a parent (journal trigger, petty
--      cash map, suspense clearing/splitting, bank import, petty cash import,
--      unvoid).
--   2. rpc_gl_integrity: posting to a parent is no longer a warning.
--   3. Changes in Equity read only leaf accounts — a parent's own postings
--      would silently vanish. Read every account (each account's OWN lines are
--      summed, so nothing is double counted).
--   4. Financial statements: a parent that is not mapped to any line, but has
--      mapped sub-accounts, used to surface as UNMAPPED_ACCOUNT. Its own
--      postings now ride on the line of its nearest mapped sub-account (the
--      "- Other" amount sits with its siblings, as in QuickBooks).
--
-- Patched by exact text replacement of the live definitions so nothing else
-- in these long functions changes; each patch must match or the migration
-- aborts.

DO $migration$
DECLARE
  r       record;
  v_def   text;
  v_new   text;
BEGIN
  FOR r IN
    SELECT * FROM (VALUES
      -- 1. Hard blocks
      ('fn_prevent_posting_non_postable',
       E'  IF v_is_postable = FALSE THEN\n    RAISE EXCEPTION\n      ''POSTING_VIOLATION: Account % is a summary/parent account (is_postable = false). Post to one of its child accounts instead.'',\n      v_acct_label USING ERRCODE = ''P0003'';\n  END IF;\n',
       E'  -- Parent (header) accounts accept postings, as in QuickBooks: reports\n  -- show them as the parent''s own "- Other" amount. No is_postable check.\n'),
      ('fn_validate_pc_account_map',
       E'  IF NOT v_acct.is_postable THEN\n    RAISE EXCEPTION\n      ''ACCOUNT_NOT_POSTABLE: account % (%) is a header account. Map to one of its children instead.'',\n      v_acct.account_code, v_acct.account_name\n      USING ERRCODE = ''P0004'';\n  END IF;\n\n',
       E''),
      ('clear_suspense_lines',
       E' OR NOT v_target.is_postable THEN',
       E' THEN'),
      ('import_bank_statement_post',
       E'IF NOT v_susp.is_active OR NOT v_susp.is_postable THEN',
       E'IF NOT v_susp.is_active THEN'),
      ('import_bank_statement_post',
       E'OR NOT v_bank.is_active OR NOT v_bank.is_postable THEN',
       E'OR NOT v_bank.is_active THEN'),
      ('import_bank_statement_post',
       E'AND a.is_active AND a.is_postable);',
       E'AND a.is_active);'),
      ('reclassify_petty_cash_suspense_lines',
       E'IF NOT v_acct.is_postable OR NOT v_acct.is_active THEN',
       E'IF NOT v_acct.is_active THEN'),
      ('resolve_petty_cash_import_lines',
       E'             WHEN NOT a.is_postable THEN ''ACCOUNT_NOT_POSTABLE''\n',
       E''),
      ('split_suspense_line',
       E'AND a.is_active AND a.is_postable)',
       E'AND a.is_active)'),
      ('unvoid_journal_entry',
       E' OR COALESCE(a.is_postable, true) = false)',
       E')'),
      -- 2. Integrity check: the POSTING_TO_PARENT warning can no longer fire
      ('rpc_gl_integrity',
       E'AND a.is_postable = false\n    AND EXISTS',
       E'AND false  -- posting to a parent is allowed (QuickBooks behaviour)\n    AND EXISTS'),
      -- 3. Changes in Equity: include parents' own postings
      ('fn_soce_period_block_v2',
       E' AND a.is_postable IS NOT FALSE',
       E''),
      ('rpc_changes_in_equity',
       E' AND a.is_postable IS NOT FALSE',
       E'')
    ) AS t(fn, old_text, new_text)
  LOOP
    SELECT pg_get_functiondef(p.oid) INTO v_def
    FROM pg_proc p
    WHERE p.pronamespace = 'public'::regnamespace AND p.proname = r.fn;

    IF v_def IS NULL THEN
      RAISE EXCEPTION 'allow_posting_to_parent: function % not found', r.fn;
    END IF;
    IF strpos(v_def, r.old_text) = 0 THEN
      RAISE EXCEPTION 'allow_posting_to_parent: expected text not found in %: %', r.fn, r.old_text;
    END IF;

    v_new := replace(v_def, r.old_text, r.new_text);
    EXECUTE v_new;
  END LOOP;
END
$migration$;

-- 4. Statement engine: an unmapped parent's own postings follow its nearest
--    mapped sub-account's line. Same output shape as before; the extra rows
--    carry depth 1 (rolled up under that line's owner).
CREATE OR REPLACE FUNCTION public.fn_fs_line_accounts_expanded(p_statement_id uuid)
 RETURNS TABLE(out_line_id uuid, out_sign text, out_value_basis text, out_owner_id uuid, out_account_id uuid, out_depth integer)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public'
AS $function$
  WITH RECURSIVE mapped AS (
    SELECT l.id AS line_id, l.sign, l.value_basis, la.account_id
    FROM public.fs_lines l
    JOIN public.fs_line_accounts la ON la.line_id = l.id
    WHERE l.statement_id = p_statement_id AND l.line_type = 'detail'
  ),
  tree AS (
    -- Seed: the mapped account itself, at depth 0. Its own direct postings are
    -- included exactly once, whether or not it also has children.
    SELECT m.line_id, m.sign, m.value_basis, m.account_id AS owner_id, m.account_id, 0 AS depth
    FROM mapped m
    UNION ALL
    -- Descend, but stop at any account that is mapped in its own right: that
    -- one belongs to its own line, and so does everything beneath it.
    SELECT t.line_id, t.sign, t.value_basis, t.owner_id, c.id, t.depth + 1
    FROM tree t
    JOIN public.accounts c ON c.parent_account_id = t.account_id
                          AND c.tenant_id = public.get_user_tenant_id()
    WHERE t.depth < 12   -- cycle guard; a COA nested deeper than this is broken
      AND NOT EXISTS (SELECT 1 FROM mapped m2 WHERE m2.account_id = c.id)
  ),
  -- Every ancestor of every covered account, with how many levels up it is.
  anc AS (
    SELECT t.line_id, t.sign, t.value_basis, t.owner_id, t.account_id AS from_id,
           a.parent_account_id AS ancestor_id, 1 AS lvl
    FROM tree t
    JOIN public.accounts a ON a.id = t.account_id
    WHERE a.parent_account_id IS NOT NULL
    UNION ALL
    SELECT x.line_id, x.sign, x.value_basis, x.owner_id, x.from_id, p.parent_account_id, x.lvl + 1
    FROM anc x
    JOIN public.accounts p ON p.id = x.ancestor_id
    WHERE p.parent_account_id IS NOT NULL AND x.lvl < 12
  ),
  -- A parent no line covers: its own postings (the QuickBooks "- Other"
  -- amount) go to the line of its nearest covered sub-account, lowest code
  -- first when several sit at the same distance.
  orphans AS (
    SELECT DISTINCT ON (x.ancestor_id)
           x.line_id, x.sign, x.value_basis, x.owner_id, x.ancestor_id AS account_id
    FROM anc x
    JOIN public.accounts fa ON fa.id = x.from_id
    WHERE NOT EXISTS (SELECT 1 FROM tree t2 WHERE t2.account_id = x.ancestor_id)
    ORDER BY x.ancestor_id, x.lvl, fa.account_code
  )
  SELECT t.line_id, t.sign, t.value_basis, t.owner_id, t.account_id, t.depth FROM tree t
  UNION ALL
  SELECT o.line_id, o.sign, o.value_basis, o.owner_id, o.account_id, 1 FROM orphans o;
$function$;
