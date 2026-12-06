import { useMemo, useState } from "react";
import { useNavigate } from "react-router-dom";
import {
  Bell, CheckCheck, Check, AlertTriangle, Info, DollarSign, FileCheck,
  Search, ChevronRight, Inbox,
} from "lucide-react";
import { useQuery, useMutation, useQueryClient } from "@tanstack/react-query";
import { isToday, isYesterday, parseISO } from "date-fns";
import { supabase } from "@/integrations/supabase/client";
import { useAuth } from "@/contexts/AuthContext";
import { Button } from "@/components/ui/button";
import { Skeleton } from "@/components/ui/skeleton";
import { formatDateTime, formatMonth, formatRelativeTime } from "@/lib/format";
import { cn } from "@/lib/utils";

interface Notification {
  id: string;
  type: string;
  title: string;
  message: string;
  is_read: boolean;
  link: string | null;
  created_at: string;
}

// One quiet tint per type: the icon carries the colour, the text stays neutral.
const typeMeta: Record<string, { label: string; icon: typeof Bell; tint: string }> = {
  warning:   { label: "Reminder", icon: AlertTriangle, tint: "bg-destructive/10 text-destructive" },
  financial: { label: "Financial", icon: DollarSign,   tint: "bg-primary/10 text-primary" },
  approval:  { label: "Approval",  icon: FileCheck,    tint: "bg-amber-500/10 text-amber-600 dark:text-amber-400" },
  system:    { label: "System",    icon: Info,         tint: "bg-muted text-muted-foreground" },
};
const metaFor = (t: string) => typeMeta[t] ?? typeMeta.system;

function bucket(iso: string) {
  const d = parseISO(iso);
  if (isToday(d)) return "Today";
  if (isYesterday(d)) return "Yesterday";
  return formatMonth(d);
}

// Filter is either a read-state pseudo-filter or a concrete notification type.
type Filter = "all" | "unread" | "warning" | "approval" | "financial" | "system";

const FILTERS: { key: Filter; label: string }[] = [
  { key: "all", label: "All" },
  { key: "unread", label: "Unread" },
  { key: "warning", label: "Reminders" },
  { key: "approval", label: "Approvals" },
  { key: "financial", label: "Financial" },
  { key: "system", label: "System" },
];

export default function Notifications() {
  const { appUser } = useAuth();
  const navigate = useNavigate();
  const qc = useQueryClient();
  const [filter, setFilter] = useState<Filter>("all");
  const [search, setSearch] = useState("");

  const { data: notifications = [], isLoading } = useQuery<Notification[]>({
    queryKey: ["notifications"],
    enabled: !!appUser,
    refetchInterval: 60000,
    queryFn: async () => {
      const { data, error } = await supabase
        .from("notifications")
        .select("*")
        .order("created_at", { ascending: false })
        .limit(200);
      if (error) throw error;
      return (data as Notification[]) || [];
    },
  });

  const counts = useMemo(() => {
    const c: Record<Filter, number> = { all: 0, unread: 0, warning: 0, approval: 0, financial: 0, system: 0 };
    for (const n of notifications) {
      c.all += 1;
      if (!n.is_read) c.unread += 1;
      const t = (n.type in typeMeta ? n.type : "system") as Filter;
      c[t] += 1;
    }
    return c;
  }, [notifications]);

  const needsAction = useMemo(
    () => notifications.filter((n) => n.type === "warning" && !n.is_read).length,
    [notifications],
  );

  const visible = useMemo(() => {
    const q = search.trim().toLowerCase();
    return notifications.filter((n) => {
      const passFilter =
        filter === "all" ? true :
        filter === "unread" ? !n.is_read :
        filter === "system" ? !(n.type in typeMeta) || n.type === "system" :
        n.type === filter;
      const passSearch = !q || n.title.toLowerCase().includes(q) || n.message.toLowerCase().includes(q);
      return passFilter && passSearch;
    });
  }, [notifications, filter, search]);

  // Group under date headers, preserving newest-first order.
  const groups = useMemo(() => {
    const out: { label: string; items: Notification[] }[] = [];
    for (const n of visible) {
      const label = bucket(n.created_at);
      const last = out[out.length - 1];
      if (last && last.label === label) last.items.push(n);
      else out.push({ label, items: [n] });
    }
    return out;
  }, [visible]);

  const markRead = useMutation({
    mutationFn: async (id: string) => {
      const { error } = await supabase.from("notifications").update({ is_read: true }).eq("id", id);
      if (error) throw error;
    },
    onSuccess: () => qc.invalidateQueries({ queryKey: ["notifications"] }),
  });

  const markAllRead = useMutation({
    mutationFn: async () => {
      const ids = notifications.filter((n) => !n.is_read).map((n) => n.id);
      if (!ids.length) return;
      const { error } = await supabase.from("notifications").update({ is_read: true }).in("id", ids);
      if (error) throw error;
    },
    onSuccess: () => qc.invalidateQueries({ queryKey: ["notifications"] }),
  });

  const open = (n: Notification) => {
    if (!n.is_read) markRead.mutate(n.id);
    if (n.link) navigate(n.link);
  };

  return (
    <div className="max-w-4xl pb-12">
      {/* Header */}
      <div className="flex flex-wrap items-end justify-between gap-4 pb-6">
        <div>
          <h1 className="page-title">Notifications</h1>
          <p className="page-description">
            {isLoading ? "Loading…" : counts.unread === 0 ? (
              "You're all caught up."
            ) : (
              <>
                {counts.unread} unread
                {needsAction > 0 && (
                  <span className="text-destructive"> · {needsAction} need{needsAction === 1 ? "s" : ""} action</span>
                )}
              </>
            )}
          </p>
        </div>
        {counts.unread > 0 && (
          <Button variant="outline" size="sm" onClick={() => markAllRead.mutate()} disabled={markAllRead.isPending}>
            <CheckCheck className="h-4 w-4" /> Mark all read
          </Button>
        )}
      </div>

      {/* Toolbar */}
      <div className="mb-4 flex flex-wrap items-center justify-between gap-3">
        <div className="flex flex-wrap items-center gap-1" role="tablist" aria-label="Filter notifications">
          {FILTERS.map((f) => {
            const active = filter === f.key;
            const c = counts[f.key];
            return (
              <button
                key={f.key}
                role="tab"
                aria-selected={active}
                onClick={() => setFilter(f.key)}
                className={cn(
                  "inline-flex h-8 items-center gap-1.5 rounded-md px-3 text-sm transition-colors",
                  active
                    ? "bg-foreground text-background font-medium"
                    : "text-muted-foreground hover:bg-muted hover:text-foreground",
                )}
              >
                {f.label}
                {c > 0 && (
                  <span className={cn("tabular-nums text-xs", active ? "opacity-70" : "text-muted-foreground/70")}>
                    {c}
                  </span>
                )}
              </button>
            );
          })}
        </div>
        <label className="flex h-9 w-full items-center gap-2 rounded-md border border-input bg-background px-3 sm:w-64">
          <Search className="h-4 w-4 shrink-0 text-muted-foreground" />
          <input
            type="text"
            placeholder="Search notifications"
            value={search}
            onChange={(e) => setSearch(e.target.value)}
            className="w-full bg-transparent text-sm text-foreground outline-none placeholder:text-muted-foreground"
          />
        </label>
      </div>

      {/* Feed */}
      <div className="space-y-6">
        {isLoading ? (
          <div className="divide-y divide-border overflow-hidden rounded-lg border border-border bg-card shadow-sm">
            {Array.from({ length: 5 }).map((_, i) => (
              <div key={i} className="flex gap-4 px-5 py-4">
                <Skeleton className="h-9 w-9 shrink-0 rounded-md" />
                <div className="flex-1 space-y-2">
                  <Skeleton className="h-4 w-1/3" />
                  <Skeleton className="h-4 w-2/3" />
                </div>
              </div>
            ))}
          </div>
        ) : visible.length === 0 ? (
          <div className="rounded-lg border border-dashed border-border bg-card px-6 py-20 text-center">
            <Inbox className="mx-auto mb-3 h-8 w-8 text-muted-foreground/40" />
            <p className="text-sm font-medium text-foreground">
              {search ? "No matches" : filter === "unread" ? "No unread notifications" : "Nothing here yet"}
            </p>
            <p className="mt-1 text-sm text-muted-foreground">
              {search ? "Try a different search term." : "Invoice reminders, approvals and alerts will show up here."}
            </p>
          </div>
        ) : (
          groups.map((g) => (
            <section key={g.label}>
              <h2 className="mb-2 px-1 text-xs font-semibold uppercase tracking-wide text-muted-foreground">
                {g.label}
              </h2>
              <ul className="divide-y divide-border overflow-hidden rounded-lg border border-border bg-card shadow-sm">
                {g.items.map((n) => {
                  const meta = metaFor(n.type);
                  const Icon = meta.icon;
                  return (
                    <li key={n.id} className="group relative flex items-start">
                      <button
                        type="button"
                        onClick={() => open(n)}
                        className="flex min-w-0 flex-1 items-start gap-4 px-5 py-4 text-left transition-colors hover:bg-muted/60 focus-visible:bg-muted/60 focus-visible:outline-none"
                      >
                        <span className={cn("mt-0.5 flex h-9 w-9 shrink-0 items-center justify-center rounded-md", meta.tint)}>
                          <Icon className="h-4 w-4" />
                        </span>
                        <span className="min-w-0 flex-1">
                          <span className="flex items-center gap-2">
                            {!n.is_read && <span className="h-2 w-2 shrink-0 rounded-full bg-primary" aria-label="Unread" />}
                            <span className={cn("truncate text-sm text-foreground", !n.is_read ? "font-semibold" : "font-medium")}>
                              {n.title}
                            </span>
                          </span>
                          <span className="mt-1 block text-sm leading-relaxed text-foreground/75 line-clamp-2">
                            {n.message}
                          </span>
                          <span className="mt-2 flex items-center gap-2 text-xs text-muted-foreground">
                            <span>{meta.label}</span>
                            <span aria-hidden="true">·</span>
                            <time dateTime={n.created_at} title={formatDateTime(n.created_at)}>
                              {formatRelativeTime(n.created_at)}
                            </time>
                            {n.link && (
                              <span className="ml-auto inline-flex items-center gap-0.5 font-medium text-primary">
                                Open <ChevronRight className="h-3.5 w-3.5" />
                              </span>
                            )}
                          </span>
                        </span>
                      </button>
                      {!n.is_read && (
                        <Button
                          variant="ghost"
                          size="icon"
                          title="Mark as read"
                          aria-label="Mark as read"
                          onClick={() => markRead.mutate(n.id)}
                          className="mr-3 mt-3.5 h-8 w-8 shrink-0 text-muted-foreground opacity-0 transition-opacity hover:text-foreground focus-visible:opacity-100 group-hover:opacity-100"
                        >
                          <Check className="h-4 w-4" />
                        </Button>
                      )}
                    </li>
                  );
                })}
              </ul>
            </section>
          ))
        )}
      </div>
    </div>
  );
}
