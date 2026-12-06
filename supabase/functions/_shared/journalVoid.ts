// Shared helpers for edge-function flows that undo a posted document with a
// mirrored reversal (invoice void/unpost, credit-note void, receipt void).
//
// Reversal model (2026-12-06, see docs/specs/00-platform.md): the original entry
// stays `posted` (reports keep counting it) and is linked to its reversal through
// `journal_entries.reversed_by`; the pair nets to zero. The original is never set
// to `voided` as well: reports skip voided entries, so void + reversal undid the
// document twice. `idx_je_unique_source` ignores reversed originals, which is what
// lets an unposted invoice be posted again.
//
// Order in every flow: insert the reversal header and lines, then markReversed().
// If any of those fail, discardReversal() removes the partial reversal, so the
// ledger is never left with half a reversal.
//
// The original is not modified beyond `reversed_by`, so a document whose entry is
// cleared in a completed bank reconciliation can be reversed: the reversal's bank
// line simply shows up on the next statement.

// deno-lint-ignore no-explicit-any
type Admin = any;

/** Links the original to its reversal. Returns an error message, or null on success. */
export async function markReversed(admin: Admin, originalJeId: string, reversalJeId: string): Promise<string | null> {
  const { data, error } = await admin
    .from("journal_entries")
    .update({ reversed_by: reversalJeId })
    .eq("id", originalJeId)
    .eq("status", "posted")
    .is("reversed_by", null)
    .select("id");
  if (error) return String(error.message ?? error);
  if (!data || data.length !== 1) {
    return "The original journal entry is no longer a live posted entry (it may have been reversed or voided meanwhile).";
  }
  return null;
}

/** Removes a reversal that could not be completed and unlinks the original if it was linked. */
export async function discardReversal(admin: Admin, reversalJeId: string, originalJeId?: string | null): Promise<void> {
  if (originalJeId) {
    const { error: unlinkErr } = await admin
      .from("journal_entries")
      .update({ reversed_by: null })
      .eq("id", originalJeId)
      .eq("reversed_by", reversalJeId);
    if (unlinkErr) console.error("discardReversal: could not unlink original", originalJeId, unlinkErr.message);
  }
  await admin.from("journal_lines").delete().eq("journal_entry_id", reversalJeId);
  const { error } = await admin.from("journal_entries").delete().eq("id", reversalJeId);
  if (error) console.error("discardReversal: could not remove reversal", reversalJeId, error.message);
}
