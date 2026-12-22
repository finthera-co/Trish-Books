// QuickBooks-grade Reconciliation Engine Core
// Deterministic. Snapshot-based. Invariant-enforced. State-machine guarded.
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.45.0";
import { executeRuleAction, ruleConditionMatches } from "../_shared/ruleActions.ts";
import { corsHeaders } from "../_shared/cors.ts";
import { clientIp, enforceRateLimit } from "../_shared/rate-limit.ts";
import { enumOf, uuid, validateBody } from "../_shared/validate.ts";

// Matching tolerance (amount comparisons between bank and ledger).
const EPS = 0.01;
// Balance tolerance: same as the workspace's `canComplete` (< 0.005).
const BALANCE_EPS = 0.005;
// PostgREST page size for candidate reads; loops advance by page.length.
const PAGE = 1000;
// Max ids per `.in()` filter, to keep query strings short.
const IN_CHUNK = 100;

// ---------- State machine ----------
// Keyed on bank_feed_transactions.status, the ONLY feed status column (the old
// `state` column was dropped in 20261206140000). The lock lives on
// bank_reconciliations.locked_at, not on feed rows.
const TRANSITIONS: Record<string, string[]> = {
  unmatched: ["suggested", "matched", "rule_matched"],
  suggested: ["matched", "unmatched"],
  matched: ["unmatched"],
  rule_matched: ["unmatched"],
};
const RESOLVED_STATUSES = ["matched", "rule_matched"];
function assertTransition(from: string, to: string) {
  const allowed = TRANSITIONS[from] ?? [];
  if (!allowed.includes(to)) {
    throw new Error(`Invalid state transition: ${from} -> ${to}`);
  }
}

// ---------- Pure helpers ----------
function near(a: number, b: number, eps = EPS) {
  return Math.abs(a - b) <= eps;
}
function dateDistance(a: string, b: string) {
  const da = new Date(a).getTime();
  const db = new Date(b).getTime();
  return Math.abs(Math.round((da - db) / 86400000));
}
function tokenSim(a: string, b: string) {
  const A = new Set((a || "").toLowerCase().split(/\W+/).filter(Boolean));
  const B = new Set((b || "").toLowerCase().split(/\W+/).filter(Boolean));
  if (!A.size || !B.size) return 0;
  let inter = 0;
  for (const t of A) if (B.has(t)) inter++;
  return inter / Math.min(A.size, B.size);
}

// ---------- Matching tiers (deterministic) ----------
// Each tier returns a `trace` describing the contributing fields and points,
// plus a `tier_reason` summary so the UI can explain *why* a match fired.
function exactSourceMatch(b: any, candidates: any[]) {
  if (!b.reference_number) return null;
  const ref = String(b.reference_number).trim().toLowerCase();
  for (const c of candidates) {
    const cref = (c.je_reference || "").toLowerCase();
    if (cref && (cref === ref || cref.includes(ref) || ref.includes(cref))) {
      const signed = c.debit - c.credit;
      if (near(Math.abs(signed), Math.abs(b.amount))) {
        const trace = [
          { factor: "reference_number", bank: b.reference_number, ledger: c.je_reference, match: true, points: 60 },
          { factor: "amount", bank: b.amount, ledger: signed, match: true, points: 40 },
        ];
        return {
          type: "SOURCE", target: c, score: 100,
          tier_reason: "Exact reference number AND amount match",
          trace,
        };
      }
    }
  }
  return null;
}

// AP tier: vendor-aware matching for bank outflows against AP payment journal lines.
// Bank outflow = negative; AP payment on bank account = credit (signed < 0).
// Boost on (a) bill_no in description, (b) vendor name token similarity.
function apMatch(b: any, candidates: any[]) {
  if (Number(b.amount) >= 0) return null;
  const desc = (b.description || "").toLowerCase();
  const ref = (b.reference_number || "").toLowerCase();
  let best: any = null;
  let bestScore = 0;
  let bestTrace: any[] = [];
  for (const c of candidates) {
    if (!c.is_ap_payment) continue;
    const signed = c.debit - c.credit;
    if (!near(signed, b.amount)) continue;
    const dd = dateDistance(b.transaction_date, c.entry_date);
    if (dd > 14) continue;
    const trace: any[] = [];
    let s = 70;
    trace.push({ factor: "ap_payment_amount", bank: b.amount, ledger: signed, match: true, points: 70 });
    trace.push({ factor: "date_distance", days: dd, points: dd <= 2 ? 10 : dd <= 7 ? 5 : 0 });
    if (dd <= 2) s += 10;
    else if (dd <= 7) s += 5;
    if (c.bill_no) {
      const bn = String(c.bill_no).toLowerCase();
      const hit = bn && (desc.includes(bn) || ref.includes(bn));
      if (hit) { s += 15; trace.push({ factor: "bill_no", value: c.bill_no, found_in: desc.includes(bn) ? "description" : "reference", points: 15 }); }
    }
    if (c.vendor_name) {
      const sim = tokenSim(b.description || "", c.vendor_name);
      const pts = Math.round(sim * 15);
      s += pts;
      trace.push({ factor: "vendor_name_similarity", vendor: c.vendor_name, similarity: sim.toFixed(2), points: pts });
    }
    if (s > bestScore) { best = c; bestScore = s; bestTrace = trace; }
  }
  if (bestScore >= 90) return {
    type: "AP_AUTO", target: best, score: bestScore,
    tier_reason: `AP payment matched to vendor ${best.vendor_name || "(unknown)"} with high confidence`,
    trace: bestTrace,
  };
  if (bestScore >= 75) return {
    type: "AP_SUGGEST", target: best, score: bestScore,
    tier_reason: `AP payment likely matches vendor ${best.vendor_name || "(unknown)"} — needs review`,
    trace: bestTrace,
  };
  return null;
}

// `ruleConditionMatches` is imported from ../_shared/ruleActions.ts so the
// condition logic is identical across both matching engines.

// Engine RULE tier: prefer user rule that ALSO has a matching ledger candidate.
// Returns { type: "RULE", target, score: 92, rule } when a rule fires AND a
// same-amount ledger line exists within 7 days. Pure ledger fallback returns
// score 90 like before.
function ruleMatch(b: any, candidates: any[], userRules: any[]) {
  for (const rule of userRules) {
    if (!ruleConditionMatches(rule, b)) continue;
    const ruleTrace = [{
      factor: "user_rule",
      rule_name: rule.name,
      condition: `${rule.condition_field} ${rule.condition_operator} ${rule.condition_value ?? ""}`.trim(),
      matched: true,
      points: 60,
    }];
    for (const c of candidates) {
      const signed = c.debit - c.credit;
      const dd = dateDistance(b.transaction_date, c.entry_date);
      if (near(signed, b.amount) && dd <= 7) {
        return {
          type: "RULE", target: c, score: 92, rule,
          tier_reason: `Rule "${rule.name}" matched and a same-amount ledger line was found within ${dd}d`,
          trace: [
            ...ruleTrace,
            { factor: "amount", bank: b.amount, ledger: signed, match: true, points: 22 },
            { factor: "date_distance", days: dd, points: 10 },
          ],
        };
      }
    }
    return {
      type: "RULE_ONLY", target: null, score: 88, rule,
      tier_reason: `Rule "${rule.name}" matched but no ledger candidate exists${rule.action_create_expense && rule.action_account_id ? " — engine will auto-create JE" : " — needs manual review"}`,
      trace: ruleTrace,
    };
  }
  for (const c of candidates) {
    const signed = c.debit - c.credit;
    const dd = dateDistance(b.transaction_date, c.entry_date);
    if (near(signed, b.amount) && dd <= 3) {
      return {
        type: "RULE", target: c, score: 90,
        tier_reason: `Deterministic amount + date match (within ${dd}d, no user rule)`,
        trace: [
          { factor: "amount", bank: b.amount, ledger: signed, match: true, points: 60 },
          { factor: "date_distance", days: dd, points: 30 },
        ],
      };
    }
  }
  return null;
}


function scoringMatch(b: any, candidates: any[]) {
  let best: any = null;
  let bestScore = 0;
  let bestTrace: any[] = [];
  for (const c of candidates) {
    const trace: any[] = [];
    let s = 0;
    const signed = c.debit - c.credit;
    if (near(signed, b.amount)) { s += 50; trace.push({ factor: "amount", bank: b.amount, ledger: signed, match: true, points: 50 }); }
    const dd = dateDistance(b.transaction_date, c.entry_date);
    const dPts = dd <= 2 ? 20 : dd <= 7 ? 10 : 0;
    if (dPts) { s += dPts; trace.push({ factor: "date_distance", days: dd, points: dPts }); }
    const sim = tokenSim(b.description || "", c.je_description || "");
    const tPts = Math.round(sim * 20);
    if (tPts) { s += tPts; trace.push({ factor: "description_similarity", similarity: sim.toFixed(2), points: tPts }); }
    if (c.account_id) { s += 10; trace.push({ factor: "account_present", points: 10 }); }
    if (s > bestScore) { best = c; bestScore = s; bestTrace = trace; }
  }
  if (bestScore >= 85) return {
    type: "SCORING", target: best, score: bestScore,
    tier_reason: `Heuristic scoring match (amount + date + description similarity)`,
    trace: bestTrace,
  };
  return null;
}

function compositeMatch(b: any, candidates: any[]) {
  const pool = candidates
    .filter((c) => Math.sign(c.debit - c.credit) === Math.sign(b.amount))
    .filter((c) => dateDistance(b.transaction_date, c.entry_date) <= 14)
    .slice(0, 6);
  const n = pool.length;
  for (let mask = 1; mask < 1 << n; mask++) {
    const bits = mask.toString(2).split("1").length - 1;
    if (bits < 2 || bits > 4) continue;
    let sum = 0;
    const group: any[] = [];
    for (let i = 0; i < n; i++) {
      if (mask & (1 << i)) {
        sum += pool[i].debit - pool[i].credit;
        group.push(pool[i]);
      }
    }
    if (near(sum, b.amount)) return {
      type: "COMPOSITE", targets: group, score: 95,
      tier_reason: `Composite: ${group.length} ledger lines sum to bank amount ${b.amount}`,
      trace: [
        { factor: "amount_sum", bank: b.amount, ledger_sum: sum, match: true, points: 60 },
        { factor: "components", count: group.length, points: 35 },
      ],
    };
  }
  return null;
}

function matchOne(b: any, candidates: any[], userRules: any[]) {
  return (
    exactSourceMatch(b, candidates) ||
    apMatch(b, candidates) ||
    ruleMatch(b, candidates, userRules) ||
    scoringMatch(b, candidates) ||
    compositeMatch(b, candidates)
  );
}

// ---------- Cleared balance (single definition) ----------
// cleared_balance = beginning_balance + Σ(debit − credit) over this
// reconciliation's reconciliation_transactions rows where cleared = true.
// difference      = statement_ending_balance − cleared_balance.
// Identical to ReconciliationWorkspace's `summary`. Bank feed amounts are
// informational only and never gate anything.
type Ledger = {
  id: string;
  account_id: string;
  journal_entry_id: string;
  debit: number;
  credit: number;
  entry_date: string;
  je_status: string;
  je_description: string | null;
  je_reference: string | null;
  cleared: boolean;
  vendor_name: string | null;
  vendor_id: string | null;
  bill_no: string | null;
  is_ap_payment: boolean;
};

function round2(n: number) {
  return Math.round(n * 100) / 100;
}

function clearedFigures(recon: any, ledger: Ledger[]) {
  const clearedSum = ledger
    .filter((l) => l.cleared)
    .reduce((s, l) => s + (l.debit - l.credit), 0);
  const clearedBalance = round2(Number(recon.beginning_balance) + clearedSum);
  const difference = round2(Number(recon.statement_ending_balance) - clearedBalance);
  return { clearedSum: round2(clearedSum), clearedBalance, difference };
}

// ---------- Invariants ----------
// (A former `double_entry_balance` check compared the bank account's total
// debits with its total credits. One account's debits and credits only match
// when its balance is zero, so it failed every real reconciliation. Removed.)
type InvResult = { name: string; expected: number; actual: number; delta: number; passed: boolean };
function checkInvariants(args: {
  beginningBalance: number;
  statementEnding: number;
  clearedSum: number;
}): InvResult[] {
  const expectedCleared = round2(args.statementEnding - args.beginningBalance);
  const delta = round2(expectedCleared - args.clearedSum);
  return [
    {
      name: "cleared_matches_statement_delta",
      expected: expectedCleared,
      actual: args.clearedSum,
      delta,
      passed: Math.abs(delta) < BALANCE_EPS,
    },
  ];
}

// ---------- Loaders ----------
// Candidates are this reconciliation's own reconciliation_transactions rows
// (copied in by start_bank_reconciliation), never the account's whole history,
// and never a `.in()` list of line ids.
async function loadLedger(supabase: any, reconciliationId: string, tenantId: string): Promise<Ledger[]> {
  const out: Ledger[] = [];
  let from = 0;
  for (;;) {
    const { data, error } = await supabase
      .from("reconciliation_transactions")
      .select("id, cleared, journal_line_id, journal_lines!inner(id, account_id, debit, credit, journal_entries!inner(id, entry_date, status, tenant_id, description, reference))")
      .eq("reconciliation_id", reconciliationId)
      .order("id", { ascending: true })
      .range(from, from + PAGE - 1);
    if (error) throw error;
    const page = data || [];
    for (const rt of page) {
      const jl = (rt as any).journal_lines;
      const je = jl?.journal_entries;
      if (!jl || !je || je.tenant_id !== tenantId) continue;
      out.push({
        id: jl.id,
        account_id: jl.account_id,
        journal_entry_id: je.id,
        debit: Number(jl.debit) || 0,
        credit: Number(jl.credit) || 0,
        entry_date: je.entry_date,
        je_status: je.status,
        je_description: je.description,
        je_reference: je.reference,
        cleared: !!(rt as any).cleared,
        vendor_name: null,
        vendor_id: null,
        bill_no: null,
        is_ap_payment: false,
      });
    }
    if (page.length === 0) break;
    from += page.length;
  }
  return out;
}

// Attach AP subledger context (vendor-aware AP matching), in short chunks.
async function enrichWithAp(supabase: any, ledger: Ledger[], tenantId: string) {
  const jeIds = [...new Set(ledger.map((l) => l.journal_entry_id))];
  const byJe = new Map<string, any>();
  for (let i = 0; i < jeIds.length; i += IN_CHUNK) {
    const { data, error } = await supabase
      .from("ap_subledger")
      .select("journal_id, vendor_id, bill_no, vendors(name)")
      .in("journal_id", jeIds.slice(i, i + IN_CHUNK))
      .eq("tenant_id", tenantId);
    if (error) throw error;
    for (const a of data || []) byJe.set(a.journal_id, a);
  }
  for (const l of ledger) {
    const ap = byJe.get(l.journal_entry_id);
    if (ap) {
      l.is_ap_payment = true;
      l.vendor_id = ap.vendor_id;
      l.vendor_name = ap.vendors?.name || null;
      l.bill_no = ap.bill_no;
    }
  }
}

async function clearLine(supabase: any, reconciliationId: string, lineId: string, date: string) {
  // Relies on UNIQUE (reconciliation_id, journal_line_id)
  // (reconciliation_transactions_recon_line_uniq).
  const { error } = await supabase.from("reconciliation_transactions").upsert(
    { reconciliation_id: reconciliationId, journal_line_id: lineId, cleared: true, cleared_date: date },
    { onConflict: "reconciliation_id,journal_line_id" },
  );
  if (error) throw error;
}

async function updateFeed(supabase: any, id: string, patch: Record<string, unknown>) {
  const { error } = await supabase.from("bank_feed_transactions").update(patch).eq("id", id);
  if (error) throw error;
}

// ---------- Main ----------
Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });

  const json = (body: unknown, status = 200, extra: Record<string, string> = {}) =>
    new Response(JSON.stringify(body), {
      status,
      headers: { ...corsHeaders, "Content-Type": "application/json", ...extra },
    });

  try {
    const supabase = createClient(
      Deno.env.get("SUPABASE_URL")!,
      Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
      { auth: { persistSession: false } },
    );

    const v = await validateBody(req, {
      reconciliation_id: uuid(),
      action:            enumOf(["snapshot", "match", "validate", "finalize"] as const),
    });
    if (!v.ok) return json({ error: v.message, fields: v.errors }, 400);
    const { reconciliation_id, action } = v.value;

    // Resolve the caller before loading anything. This handler runs entirely as
    // service_role, so nothing below applies RLS — and reconciliation_id arrives
    // in the request body. Without this, any signed-in user could name another
    // company's reconciliation and drive it, `finalize` included.
    const authHeader = req.headers.get("Authorization") ?? "";
    const token = authHeader.replace(/^Bearer\s+/i, "");
    const { data: authData } = token ? await supabase.auth.getUser(token) : { data: null };
    if (!authData?.user) return json({ error: "Unauthorized" }, 401);
    const { data: appUser } = await supabase
      .from("users")
      .select("id, tenant_id")
      .eq("auth_user_id", authData.user.id)
      .maybeSingle();
    if (!appUser?.tenant_id) return json({ error: "No tenant context for this user" }, 403);

    // Load reconciliation — scoped to the caller's tenant, so a foreign id is
    // "not found" rather than a working handle on someone else's books.
    const { data: recon, error: rErr } = await supabase
      .from("bank_reconciliations")
      .select("*")
      .eq("id", reconciliation_id)
      .eq("tenant_id", appUser.tenant_id)
      .maybeSingle();
    if (rErr) throw rErr;
    if (!recon) throw new Error("Reconciliation not found");
    // Only an in-progress, unlocked reconciliation can be driven. Completed ones are
    // locked; discarded ones are an audit trail only.
    if (recon.status !== "in_progress" || recon.locked_at) {
      return json({ error: `Reconciliation is ${recon.locked_at ? "locked" : recon.status}` }, 409);
    }

    // A client acting as the caller (anon key + caller JWT): used for the role check
    // and for finalize, which must go through complete_bank_reconciliation so the
    // server-side completion rules (and the caller's role) apply.
    const userClient = createClient(
      Deno.env.get("SUPABASE_URL")!,
      Deno.env.get("SUPABASE_ANON_KEY")!,
      { auth: { persistSession: false }, global: { headers: { Authorization: authHeader } } },
    );
    if (action === "match" || action === "finalize") {
      const { data: canWrite, error: cwErr } = await userClient.rpc("can_write_banking");
      if (cwErr) throw cwErr;
      if (!canWrite) return json({ error: "You do not have permission to change bank reconciliations" }, 403);
    }

    // Keyed on the caller as well as the tenant.
    const { blocked, headers: rlHeaders } = await enforceRateLimit(
      supabase,
      "reconcile-engine",
      { userId: appUser.id, tenantId: appUser.tenant_id, ip: clientIp(req) },
    );
    if (blocked) return blocked;

    const ledger = await loadLedger(supabase, reconciliation_id, recon.tenant_id);
    await enrichWithAp(supabase, ledger, recon.tenant_id);

    const { data: feed, error: fErr } = await supabase
      .from("bank_feed_transactions")
      .select("*")
      .eq("reconciliation_id", reconciliation_id)
      .eq("is_duplicate", false);
    if (fErr) throw fErr;
    const bankTxns = feed || [];

    const makeSnapshot = (status: "draft" | "locked") => {
      const { clearedBalance, difference } = clearedFigures(recon, ledger);
      return {
        tenant_id: recon.tenant_id,
        reconciliation_id,
        bank_account_id: recon.bank_account_id,
        as_of_date: recon.statement_ending_date,
        // Informational only: sum of the imported bank feed rows.
        bank_balance: round2(bankTxns.reduce((s: number, t: any) => s + Number(t.amount), 0)),
        // Signed sum of this reconciliation's candidate ledger lines (cleared + open),
        // not the account's full GL balance.
        ledger_balance: round2(ledger.reduce((s, l) => s + l.debit - l.credit, 0)),
        cleared_balance: clearedBalance,
        difference,
        bank_txn_count: bankTxns.length,
        ledger_line_count: ledger.length,
        payload: { bank_ids: bankTxns.map((t: any) => t.id), ledger_ids: ledger.map((l) => l.id) },
        status,
        created_by: appUser.id,
      };
    };

    // Always snapshot first.
    const { data: snapRow, error: snapErr } = await supabase
      .from("reconciliation_snapshots").insert(makeSnapshot("draft")).select().single();
    if (snapErr) throw snapErr;

    // ---- ACTION: snapshot ----
    if (action === "snapshot") return json({ ok: true, snapshot: snapRow }, 200, rlHeaders);

    // ---- ACTION: match (deterministic) ----
    if (action === "match") {
      const { data: userRules } = await supabase
        .from("reconciliation_rules")
        .select("*")
        .eq("tenant_id", recon.tenant_id)
        .eq("is_active", true)
        .order("priority", { ascending: false });
      const rules = userRules || [];

      // Open candidates: not yet cleared, still posted. A line is used at most
      // once per run, so two bank rows can never claim the same ledger line.
      const used = new Set<string>();
      const openNow = () => ledger.filter((l) => !l.cleared && l.je_status === "posted" && !used.has(l.id));

      let auto = 0, suggested = 0, composite = 0, ruleAutoCreated = 0, apMatched = 0;
      const results: any[] = [];

      for (const b of bankTxns.filter((t: any) => t.status === "unmatched")) {
        const m = matchOne(b, openNow(), rules);
        if (!m) continue;

        if (m.type === "COMPOSITE") {
          const targets = (m as any).targets as Ledger[];
          for (const t of targets) {
            await clearLine(supabase, reconciliation_id, t.id, b.transaction_date);
            t.cleared = true;
            used.add(t.id);
          }
          assertTransition(b.status, "matched");
          await updateFeed(supabase, b.id, {
            status: "matched",
            match_type: "COMPOSITE", match_confidence: m.score,
            match_metadata: {
              tier: "COMPOSITE",
              tier_reason: (m as any).tier_reason,
              trace: (m as any).trace,
              targets: targets.map((t) => t.id),
            },
          });
          composite++;
          results.push({ bank_id: b.id, type: "COMPOSITE", score: m.score });
          continue;
        }

        // RULE_ONLY: rule fired but no ledger candidate. Delegate ALL JE creation
        // to the shared executeRuleAction (same code the "AI Match" path uses).
        if (m.type === "RULE_ONLY") {
          const rule = (m as any).rule;
          const outcome = await executeRuleAction(supabase, recon, b, rule);
          if (outcome.kind === "posted") {
            ruleAutoCreated++;
            results.push({ bank_id: b.id, type: "RULE_AUTO", score: m.score, rule: rule.name });
          } else {
            assertTransition(b.status, "suggested");
            await updateFeed(supabase, b.id, {
              status: "suggested",
              match_type: "RULE_ONLY", match_confidence: m.score,
              match_metadata: {
                tier: "RULE_ONLY",
                tier_reason: (m as any).tier_reason,
                trace: (m as any).trace,
                rule_id: rule.id, rule_name: rule.name, reason: outcome.reason,
              },
            });
            suggested++;
            results.push({ bank_id: b.id, type: "RULE_ONLY", score: m.score, rule: rule.name });
          }
          continue;
        }

        const target = (m as any).target as Ledger;
        const apMeta = target?.is_ap_payment
          ? { vendor_id: target.vendor_id, vendor_name: target.vendor_name, bill_no: target.bill_no, ap_payment: true }
          : {};
        const ruleMeta = (m as any).rule ? { rule_id: (m as any).rule.id, rule_name: (m as any).rule.name } : {};
        const meta = {
          tier: m.type,
          tier_reason: (m as any).tier_reason,
          trace: (m as any).trace,
          ledger_line_id: target?.id,
          ledger_entry_date: target?.entry_date,
          ledger_reference: target?.je_reference,
          ledger_description: target?.je_description,
          ...apMeta,
          ...ruleMeta,
        };
        used.add(target.id);
        if (m.score >= 90) {
          await clearLine(supabase, reconciliation_id, target.id, b.transaction_date);
          target.cleared = true;
          assertTransition(b.status, "matched");
          await updateFeed(supabase, b.id, {
            status: "matched",
            matched_journal_line_id: target.id,
            match_type: m.type, match_confidence: m.score,
            match_metadata: meta,
          });
          auto++;
          if (target.is_ap_payment) apMatched++;
        } else {
          assertTransition(b.status, "suggested");
          await updateFeed(supabase, b.id, {
            status: "suggested",
            matched_journal_line_id: target.id,
            match_type: m.type, match_confidence: m.score,
            match_metadata: meta,
          });
          suggested++;
        }
        results.push({ bank_id: b.id, type: m.type, score: m.score });
      }

      return json({
        ok: true, snapshot: snapRow,
        auto, suggested, composite, rule_auto_created: ruleAutoCreated, ap_matched: apMatched,
        rules_loaded: rules.length, results,
      }, 200, rlHeaders);
    }

    // ---- ACTION: validate (invariants) ----
    const { clearedSum, clearedBalance, difference } = clearedFigures(recon, ledger);
    const inv = checkInvariants({
      beginningBalance: Number(recon.beginning_balance),
      statementEnding: Number(recon.statement_ending_balance),
      clearedSum,
    });
    const allPassed = inv.every((i) => i.passed);

    // Persist invariant log (immutable)
    for (const i of inv) {
      const { error } = await supabase.from("reconciliation_invariant_log").insert({
        tenant_id: recon.tenant_id,
        reconciliation_id,
        invariant_name: i.name,
        expected: i.expected, actual: i.actual, delta: i.delta, passed: i.passed,
      });
      if (error) throw error;
    }

    if (action === "validate") {
      return json({ ok: allPassed, invariants: inv, snapshot: snapRow, cleared_balance: clearedBalance, difference }, 200, rlHeaders);
    }

    // ---- ACTION: finalize ----
    if (!allPassed) {
      return json({ ok: false, error: "Invariants failed", invariants: inv, difference }, 422, rlHeaders);
    }
    // Early, more detailed answer; complete_bank_reconciliation enforces the same rule.
    const unresolved = bankTxns.filter((t: any) => !RESOLVED_STATUSES.includes(t.status));
    if (unresolved.length > 0) {
      return json({ ok: false, error: "Unresolved bank transactions", unresolved: unresolved.length }, 422, rlHeaders);
    }

    // Delegate: complete_bank_reconciliation re-checks balance (the one cleared
    // formula), closed period and unresolved feed rows, sets locked_at, and logs.
    const { data: done, error: completeErr } = await userClient.rpc("complete_bank_reconciliation", {
      p_reconciliation_id: reconciliation_id,
    });
    if (completeErr) {
      const msg = completeErr.message ?? "Could not complete reconciliation";
      const status = /RECON_FORBIDDEN/.test(msg) ? 403 : /^RECON_/.test(msg) ? 422 : 500;
      return json({ ok: false, error: msg.replace(/^RECON_[A-Z_]+:\s*/, ""), code: msg.match(/^RECON_[A-Z_]+/)?.[0] }, status, rlHeaders);
    }

    // Final immutable snapshot (status: locked). The reconciliation is already
    // committed as completed, so a failure here is logged, not surfaced as a 500.
    const { error: lockSnapErr } = await supabase
      .from("reconciliation_snapshots").insert(makeSnapshot("locked"));
    if (lockSnapErr) console.error("reconcile-engine: locked snapshot failed", lockSnapErr);

    return json({ ok: true, finalized: true, invariants: inv, cleared_balance: (done as any)?.cleared_balance ?? clearedBalance }, 200, rlHeaders);
  } catch (e: any) {
    console.error("reconcile-engine error", e);
    return json({ error: e?.message ?? "Unknown error" }, 500);
  }
});
