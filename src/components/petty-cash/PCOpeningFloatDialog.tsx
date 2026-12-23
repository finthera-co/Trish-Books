import { useEffect, useState } from "react";
import { format, subDays, parseISO } from "date-fns";
import { Landmark } from "lucide-react";
import { Dialog, DialogContent, DialogDescription, DialogHeader, DialogTitle, DialogTrigger } from "@/components/ui/dialog";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Textarea } from "@/components/ui/textarea";
import { usePCBalance, usePCLedger, usePostOpeningFloat } from "@/hooks/usePettyCash";
import { formatCurrency } from "@/lib/currency";
import { formatDate } from "@/lib/format";

interface Props {
  pcAccountId: string;
  fundName: string;
  trigger?: React.ReactNode;
}

// Posts the cash a fund already held before its history was entered:
// Dr petty cash / Cr Opening Balance Equity (post_pc_opening_float, admin only).
// The amount is never guessed: it must come from the company's own records.
export function PCOpeningFloatDialog({ pcAccountId, fundName, trigger }: Props) {
  const [open, setOpen] = useState(false);
  const [amount, setAmount] = useState<number>(0);
  const [date, setDate] = useState("");
  const [reason, setReason] = useState("");

  const { data: balance } = usePCBalance(open ? pcAccountId : undefined);
  const { data: ledger } = usePCLedger(open ? pcAccountId : undefined);
  const post = usePostOpeningFloat();

  const current = Number(balance?.remaining || 0);
  const shortfall = current < 0 ? Math.abs(current) : 0;
  const firstDate: string | undefined = ledger?.[0]?.date;

  // Default the date to the day before the fund's first entry.
  useEffect(() => {
    if (open && !date && firstDate) setDate(format(subDays(parseISO(firstDate), 1), "yyyy-MM-dd"));
  }, [open, date, firstDate]);

  const reset = () => {
    setAmount(0);
    setDate("");
    setReason("");
  };

  const handleSubmit = () => {
    post.mutate(
      { pc_account_id: pcAccountId, amount, date, reason: reason.trim() || undefined },
      { onSuccess: () => { setOpen(false); reset(); } },
    );
  };

  const canSubmit = amount > 0 && !!date && !post.isPending;

  return (
    <Dialog open={open} onOpenChange={(o) => { setOpen(o); if (!o) reset(); }}>
      <DialogTrigger asChild>
        {trigger || (
          <Button variant="outline" size="sm">
            <Landmark className="w-4 h-4 mr-1" /> Post opening float
          </Button>
        )}
      </DialogTrigger>
      <DialogContent>
        <DialogHeader>
          <DialogTitle>Opening float — {fundName}</DialogTitle>
          <DialogDescription>
            Record the cash this fund already held before its first entry in Finthera. Use the
            figure from your own records (last count or audited balance), not an estimate.
          </DialogDescription>
        </DialogHeader>
        <div className="space-y-4 pt-2">
          <div className="rounded-md border p-3 space-y-1 text-sm">
            <div className="flex justify-between">
              <span className="text-muted-foreground">Current balance</span>
              <span className={`font-medium ${current < 0 ? "text-destructive" : ""}`}>{formatCurrency(current)}</span>
            </div>
            {firstDate && (
              <div className="flex justify-between">
                <span className="text-muted-foreground">First entry</span>
                <span className="font-medium">{formatDate(firstDate)}</span>
              </div>
            )}
            {shortfall > 0 && (
              <p className="text-xs text-muted-foreground pt-1">
                The balance is {formatCurrency(shortfall)} short of zero, so the opening float was
                at least that much, unless top-ups from the bank were never recorded. If they weren't,
                record them with <span className="font-medium">Fund</span> instead.
              </p>
            )}
          </div>

          <div className="grid grid-cols-2 gap-3">
            <div className="space-y-2">
              <Label>Opening date</Label>
              <Input type="date" value={date} onChange={(e) => setDate(e.target.value)} />
            </div>
            <div className="space-y-2">
              <Label>Amount</Label>
              <Input
                type="number"
                min={0}
                step="0.01"
                value={amount || ""}
                onChange={(e) => setAmount(Number(e.target.value))}
                placeholder="0.00"
              />
            </div>
          </div>

          <div className="space-y-2">
            <Label>Source / note</Label>
            <Textarea
              value={reason}
              onChange={(e) => setReason(e.target.value)}
              placeholder="e.g. Cash count 31/03/2024, signed by the custodian"
              rows={2}
            />
          </div>

          <Button onClick={handleSubmit} disabled={!canSubmit} className="w-full">
            {post.isPending ? "Posting…" : "Post Opening Float"}
          </Button>
          <p className="text-xs text-muted-foreground">
            Posts Dr Petty Cash / Cr Opening Balance Equity (3900). One opening float per fund; reverse
            its journal entry to change it.
          </p>
        </div>
      </DialogContent>
    </Dialog>
  );
}
