import { useQuery, useMutation, useQueryClient } from "@tanstack/react-query";
import { supabase } from "@/integrations/supabase/client";
import { useAuth } from "@/contexts/AuthContext";
import { toast } from "sonner";

export function useBankReconciliations() {
  return useQuery({
    queryKey: ["bank_reconciliations"],
    queryFn: async () => {
      const { data, error } = await supabase
        .from("bank_reconciliations")
        .select("*, accounts(account_name, account_code), users!bank_reconciliations_reconciled_by_fkey(first_name, last_name)")
        .neq("status", "discarded")
        .order("created_at", { ascending: false });
      if (error) throw error;
      return data;
    },
  });
}

export function useBankReconciliation(id?: string) {
  return useQuery({
    queryKey: ["bank_reconciliation", id],
    queryFn: async () => {
      if (!id) return null;
      const { data, error } = await supabase
        .from("bank_reconciliations")
        .select("*, accounts(account_name, account_code)")
        .eq("id", id)
        .single();
      if (error) throw error;
      return data;
    },
    enabled: !!id,
  });
}

export function useReconciliationTransactions(reconciliationId?: string) {
  return useQuery({
    queryKey: ["reconciliation_transactions", reconciliationId],
    queryFn: async () => {
      if (!reconciliationId) return [];
      const { data, error } = await supabase
        .from("reconciliation_transactions")
        .select("*, journal_lines(*, journal_entries(description, reference, entry_date, status), accounts(account_name, account_code))")
        .eq("reconciliation_id", reconciliationId);
      if (error) throw error;
      return data;
    },
    enabled: !!reconciliationId,
  });
}

export function useReconciliationAdjustments(reconciliationId?: string) {
  return useQuery({
    queryKey: ["reconciliation_adjustments", reconciliationId],
    queryFn: async () => {
      if (!reconciliationId) return [];
      const { data, error } = await supabase
        .from("reconciliation_adjustments")
        .select("*")
        .eq("reconciliation_id", reconciliationId);
      if (error) throw error;
      return data;
    },
    enabled: !!reconciliationId,
  });
}

export function useReconciliationLogs(reconciliationId?: string) {
  return useQuery({
    queryKey: ["reconciliation_logs", reconciliationId],
    queryFn: async () => {
      if (!reconciliationId) return [];
      const { data, error } = await supabase
        .from("reconciliation_logs")
        .select("*, users(first_name, last_name)")
        .eq("reconciliation_id", reconciliationId)
        .order("created_at", { ascending: false });
      if (error) throw error;
      return data;
    },
    enabled: !!reconciliationId,
  });
}

export function useCreateReconciliation() {
  const queryClient = useQueryClient();
  return useMutation({
    mutationFn: async (rec: {
      bank_account_id: string;
      statement_ending_date: string;
      statement_ending_balance: number;
      beginning_balance: number;
      service_charges?: number;
      interest_earned?: number;
      notes?: string;
    }) => {
      // One server-side transaction: creates the reconciliation, copies in every
      // candidate ledger line (posted, <= statement date, not cleared in a completed
      // reconciliation) and logs the start. Uncleared items carry forward, so there
      // is no lower date bound. Never page candidates through `.in()` id lists.
      const { data: reconId, error: rpcError } = await (supabase.rpc as any)("start_bank_reconciliation", {
        p_bank_account_id: rec.bank_account_id,
        p_statement_ending_date: rec.statement_ending_date,
        p_statement_ending_balance: rec.statement_ending_balance,
        p_beginning_balance: rec.beginning_balance,
        p_service_charges: rec.service_charges ?? 0,
        p_interest_earned: rec.interest_earned ?? 0,
        p_notes: rec.notes ?? null,
      });
      if (rpcError) throw rpcError;
      if (!reconId) throw new Error("Reconciliation was not created");

      const { data, error } = await supabase
        .from("bank_reconciliations")
        .select()
        .eq("id", reconId as string)
        .single();
      if (error) throw error;
      return data;
    },
    onSuccess: () => {
      queryClient.invalidateQueries({ queryKey: ["bank_reconciliations"] });
      toast.success("Reconciliation started");
    },
    onError: (e: Error) => toast.error(reconErrorMessage(e)),
  });
}

export function useToggleClearTransaction() {
  const queryClient = useQueryClient();
  const { appUser } = useAuth();
  return useMutation({
    mutationFn: async ({ id, cleared, reconciliationId }: { id: string; cleared: boolean; reconciliationId: string }) => {
      const { error } = await supabase
        .from("reconciliation_transactions")
        .update({ cleared, cleared_date: cleared ? new Date().toISOString().split("T")[0] : null })
        .eq("id", id);
      if (error) throw error;

      await supabase.from("reconciliation_logs").insert({
        reconciliation_id: reconciliationId,
        user_id: appUser?.id,
        action: cleared ? "transaction_marked_cleared" : "transaction_unmarked",
        affected_transaction_id: id,
      });
    },
    onSuccess: (_, variables) => {
      queryClient.invalidateQueries({ queryKey: ["reconciliation_transactions", variables.reconciliationId] });
    },
    onError: (e: Error) => toast.error(e.message),
  });
}

// Server errors arrive as "RECON_CODE: human message"; show the human part.
export function reconErrorMessage(e: unknown): string {
  const msg = (e as { message?: string })?.message ?? String(e);
  const m = /^RECON_[A-Z_]+:\s*(.*)$/s.exec(msg);
  return m ? m[1] : msg;
}

function invalidateRecon(queryClient: ReturnType<typeof useQueryClient>, id?: string) {
  queryClient.invalidateQueries({ queryKey: ["bank_reconciliations"] });
  queryClient.invalidateQueries({ queryKey: ["last_reconciliation"] });
  if (id) {
    queryClient.invalidateQueries({ queryKey: ["bank_reconciliation", id] });
    queryClient.invalidateQueries({ queryKey: ["reconciliation_transactions", id] });
    queryClient.invalidateQueries({ queryKey: ["reconciliation_logs", id] });
    queryClient.invalidateQueries({ queryKey: ["bank_feed_transactions", id] });
  }
}

// complete_bank_reconciliation decides on the server: balanced (one cleared
// formula), period open, no unmatched/suggested feed rows. Sets locked_at.
export function useCompleteReconciliation() {
  const queryClient = useQueryClient();
  return useMutation({
    mutationFn: async ({ id }: { id: string }) => {
      const { data, error } = await (supabase.rpc as any)("complete_bank_reconciliation", {
        p_reconciliation_id: id,
      });
      if (error) throw error;
      return data as { reconciliation_id: string; cleared_balance: number; difference: number };
    },
    onSuccess: (_, { id }) => {
      invalidateRecon(queryClient, id);
      toast.success("Reconciliation completed");
    },
    onError: (e: Error) => toast.error(reconErrorMessage(e)),
  });
}

// Only the latest reconciliation of an account can be undone (server-enforced).
export function useUndoReconciliation() {
  const queryClient = useQueryClient();
  return useMutation({
    mutationFn: async (id: string) => {
      const { error } = await (supabase.rpc as any)("undo_bank_reconciliation", { p_reconciliation_id: id });
      if (error) throw error;
    },
    onSuccess: (_, id) => {
      invalidateRecon(queryClient, id);
      toast.success("Reconciliation undone");
    },
    onError: (e: Error) => toast.error(reconErrorMessage(e)),
  });
}

// Soft discard of an in-progress reconciliation: releases its candidate lines and
// statement rows; the row and its audit trail stay with status 'discarded'.
export function useDiscardReconciliation() {
  const queryClient = useQueryClient();
  return useMutation({
    mutationFn: async (id: string) => {
      const { error } = await (supabase.rpc as any)("discard_bank_reconciliation", { p_reconciliation_id: id });
      if (error) throw error;
    },
    onSuccess: (_, id) => {
      invalidateRecon(queryClient, id);
      toast.success("Reconciliation discarded");
    },
    onError: (e: Error) => toast.error(reconErrorMessage(e)),
  });
}

// One transaction on the server: JE + lines + adjustment row + cleared bank line + log.
export function useCreateReconciliationAdjustment() {
  const queryClient = useQueryClient();
  return useMutation({
    mutationFn: async (adj: {
      reconciliation_id: string;
      bank_account_id?: string;
      account_id: string;
      amount: number;
      description: string;
      adjustment_type: "charge" | "interest";
      date: string;
    }) => {
      const { data, error } = await (supabase.rpc as any)("add_reconciliation_adjustment", {
        p_reconciliation_id: adj.reconciliation_id,
        p_account_id: adj.account_id,
        p_amount: adj.amount,
        p_type: adj.adjustment_type,
        p_description: adj.description,
        p_date: adj.date,
      });
      if (error) throw error;
      return data as string;
    },
    onSuccess: (_, variables) => {
      queryClient.invalidateQueries({ queryKey: ["reconciliation_transactions", variables.reconciliation_id] });
      queryClient.invalidateQueries({ queryKey: ["reconciliation_adjustments", variables.reconciliation_id] });
      queryClient.invalidateQueries({ queryKey: ["reconciliation_logs", variables.reconciliation_id] });
      queryClient.invalidateQueries({ queryKey: ["journal_entries"] });
      queryClient.invalidateQueries({ queryKey: ["period_account_movements"] });
      toast.success("Adjustment added");
    },
    onError: (e: Error) => toast.error(reconErrorMessage(e)),
  });
}

export function useLastReconciliation(bankAccountId?: string) {
  return useQuery({
    queryKey: ["last_reconciliation", bankAccountId],
    queryFn: async () => {
      if (!bankAccountId) return null;
      const { data, error } = await supabase
        .from("bank_reconciliations")
        .select("*")
        .eq("bank_account_id", bankAccountId)
        .eq("status", "reconciled")
        .order("statement_ending_date", { ascending: false })
        .limit(1)
        .maybeSingle();
      if (error) throw error;
      return data;
    },
    enabled: !!bankAccountId,
  });
}
