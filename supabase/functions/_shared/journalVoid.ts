// Shared helpers for edge-function flows that void a journal entry and post a
// mirrored reversal (invoice void/unpost, credit-note void, receipt void).
//
// Since 2026-12-06 a journal entry with a line cleared in a completed bank
// reconciliation cannot leave `posted` (trigger trg_guard_reconciled_journal_entry,
// raises RECON_ENTRY_RECONCILED). These flows used to ignore the void's result and
// post the reversal anyway, double-counting the document. The contract now:
//   1. reconciledBlock()   before any write: refuse with a readable message.
//   2. voidJournalEntry()  first write: error or 0 rows -> stop, nothing written.
//   3. restoreOriginal()   if the reversal header/lines fail after the void.
// All take the service-role client; the guards apply to service_role too.

// deno-lint-ignore no-explicit-any
type Admin = any;

const fmtDate = (iso: string) => {
  const [y, m, d] = iso.slice(0, 10).split("-");
  return `${d}/${m}/${y}`;
};

/** Message to return if the entry is part of a completed reconciliation, else null. */
export async function reconciledBlock(admin: Admin, journalEntryId: string, docLabel: string): Promise<string | null> {
  const { data, error } = await admin.rpc("journal_entry_reconciled_in", { p_journal_entry_id: journalEntryId });
  if (error) throw new Error(`Reconciliation check failed: ${error.message}`);
  if (!data) return null;
  return `This ${docLabel} is part of a completed bank reconciliation (statement ${fmtDate(String(data))}). ` +
    "Undo that reconciliation in Banking → Reconciliation first.";
}

/** Voids the entry. Returns an error message (nothing changed) or null on success. */
export async function voidJournalEntry(admin: Admin, journalEntryId: string, userId: string): Promise<string | null> {
  const { data, error } = await admin
    .from("journal_entries")
    .update({ status: "voided", voided_at: new Date().toISOString(), voided_by: userId })
    .eq("id", journalEntryId)
    .neq("status", "voided")
    .select("id");
  if (error) return String(error.message ?? error).replace(/^RECON_[A-Z_]+:\s*/, "");
  if (!data || data.length !== 1) {
    return "The original journal entry could not be voided (it may have been changed or voided meanwhile). Nothing was reversed.";
  }
  return null;
}

/**
 * Undo a void after the reversal failed: drop the reversal header (if any; it has no
 * lines yet or its lines failed) and put the original back to posted, so the ledger
 * is never left with a voided original and no reversal.
 */
export async function restoreOriginal(admin: Admin, originalJeId: string, reversalJeId?: string | null): Promise<void> {
  if (reversalJeId) {
    await admin.from("journal_lines").delete().eq("journal_entry_id", reversalJeId);
    const { error: delErr } = await admin.from("journal_entries").delete().eq("id", reversalJeId);
    if (delErr) console.error("restoreOriginal: could not remove reversal header", reversalJeId, delErr.message);
  }
  const { error } = await admin
    .from("journal_entries")
    .update({ status: "posted", voided_at: null, voided_by: null })
    .eq("id", originalJeId);
  if (error) console.error("restoreOriginal: could not re-post original", originalJeId, error.message);
}
