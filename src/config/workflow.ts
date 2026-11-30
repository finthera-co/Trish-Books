import {
  type LucideIcon,
  Store,
  FileText,
  CreditCard,
  Package,
  Calendar,
  Contact,
  ClipboardList,
  Wallet,
  Receipt,
  RefreshCw,
  Box,
  UserCheck,
  Clock,
  DollarSign,
  AlertTriangle,
  BookOpen,
  Warehouse,
  Landmark,
  Coins,
  TrendingDown,
  Scale,
  BarChart3,
  CalendarCheck,
  FileSpreadsheet,
  CheckCheck,
} from "lucide-react";

export interface WorkflowNode {
  id: string; // stable, unique across the whole map
  label: string; // 1–2 words, sentence case
  icon: LucideIcon;
  path: string | null; // null => "Soon" tile, not clickable
  moduleId: string; // passed directly to isModuleAllowed() — see note below
  col: number; // 1-based grid column within its band
  emphasis?: boolean; // primary action in the band (e.g. Create Invoice)
}

export interface WorkflowEdge {
  from: string; // node id
  to: string; // node id
  /** "top" -> "top" draws an arc above the row, for a branch between two
   *  non-adjacent nodes in the same band (a straight line would run behind
   *  the nodes in between). */
  fromSide: "right" | "bottom" | "top";
  toSide: "left" | "top";
  /** "trunk" = the backbone connecting one band's process into the next; renders
   *  bolder so the page reads as one continuous flow instead of separate bands.
   *  "reveal" = hidden by default, drawn only while one of its two endpoints is
   *  hovered — used for rail links, which would otherwise clutter the default
   *  view. Defaults to "branch" (the ordinary lighter intra-band line). */
  weight?: "trunk" | "branch" | "reveal";
}

export interface WorkflowBand {
  id: string;
  label: string; // band header pill text
  accentVar: string; // bare CSS var ref, e.g. "var(--warning)" — composed as hsl(var) at use sites
  nodes: WorkflowNode[];
  edges: WorkflowEdge[]; // intra-band edges only
}

// ─────────────────────────────────────────────────────────────────────────
// moduleId note (CONFIRM 1): useSubscriptionLimits().isModuleAllowed(module)
// is called elsewhere in the app (AppSidebar, NavRail) with a ROUTE PATH, not
// a module-config key — it looks the path up in PATH_TO_MODULE and falls
// back to matching the raw string against the tenant's plan features. So
// every moduleId below is simply that node's own `path`, which makes
// `isModuleAllowed(node.moduleId)` behave exactly like the existing call
// sites. Soon-tile nodes (path: null) carry the path they would have if the
// route existed; it's inert since path === null already disables the tile.
// ─────────────────────────────────────────────────────────────────────────

// The map follows the accounting cycle in both directions. Top to bottom:
// operational bands (purchases, sales, payroll) produce source documents,
// Banking settles and proves cash, Accounting turns everything into ledgers,
// statements and a closed period. Left to right: every band shares one set of
// stage columns (master data -> documents -> settlement -> books -> reports
// -> close), so every arrow — inside a band or across bands — points right or
// straight down, never back.
export const WORKFLOW_BANDS: WorkflowBand[] = [
  {
    // Procure-to-pay: a PO commits the spend before the vendor bill arrives,
    // the bill recognises the liability, payment settles it, aging reviews
    // what is still owed.
    id: "purchases",
    label: "Purchases",
    accentVar: "var(--warning)",
    nodes: [
      { id: "vendors", label: "Vendors", icon: Store, path: "/accounting/vendors", moduleId: "/accounting/vendors", col: 1 },
      // /accounting/procurement doesn't exist yet — "Soon" tile, not an invented route.
      { id: "procurement", label: "Purchase Orders", icon: Package, path: null, moduleId: "/accounting/procurement", col: 2 },
      { id: "enter-bills", label: "Enter Bills", icon: FileText, path: "/accounting/bills", moduleId: "/accounting/bills", col: 3 },
      { id: "pay-bills", label: "Pay Bills", icon: CreditCard, path: "/accounting/bills?filter=unpaid", moduleId: "/accounting/bills", col: 4 },
      { id: "ap-aging", label: "AP Aging", icon: Calendar, path: "/accounting/ap-aging", moduleId: "/accounting/ap-aging", col: 5 },
    ],
    edges: [
      { from: "vendors", to: "procurement", fromSide: "right", toSide: "left" },
      { from: "procurement", to: "enter-bills", fromSide: "right", toSide: "left" },
      { from: "enter-bills", to: "pay-bills", fromSide: "right", toSide: "left" },
      { from: "pay-bills", to: "ap-aging", fromSide: "right", toSide: "left" },
    ],
  },
  {
    // Order-to-cash: quote, invoice (revenue recognised, IFRS 15), collect,
    // and review what is still outstanding (IFRS 9 aging). Credit notes
    // branch off invoices; products is set-up data.
    id: "sales",
    label: "Sales",
    accentVar: "var(--success)",
    nodes: [
      { id: "customers", label: "Customers", icon: Contact, path: "/sales/customers", moduleId: "/sales/customers", col: 1 },
      { id: "quotations", label: "Quotations", icon: ClipboardList, path: "/sales/quotes", moduleId: "/sales/quotes", col: 2 },
      { id: "create-invoice", label: "Create Invoice", icon: Wallet, path: "/sales/invoices/new", moduleId: "/sales/invoices/new", col: 3, emphasis: true },
      { id: "invoices", label: "Invoices", icon: Receipt, path: "/sales/invoices", moduleId: "/sales/invoices", col: 4 },
      { id: "receive-payment", label: "Receive Payment", icon: CreditCard, path: "/accounting/receive-payment", moduleId: "/accounting/receive-payment", col: 5 },
      { id: "ar-aging", label: "AR Aging", icon: Calendar, path: "/accounting/ar-aging", moduleId: "/accounting/ar-aging", col: 6 },
      { id: "credit-notes", label: "Credit Notes", icon: RefreshCw, path: "/accounting/credit-notes", moduleId: "/accounting/credit-notes", col: 7 },
      // Products (with their tax codes) are set-up data used on quote and
      // invoice lines — a reference list, not a step, so no arrow.
      { id: "products-taxes", label: "Products", icon: Box, path: "/sales/products-taxes", moduleId: "/sales/products-taxes", col: 8 },
    ],
    edges: [
      { from: "customers", to: "quotations", fromSide: "right", toSide: "left" },
      { from: "quotations", to: "create-invoice", fromSide: "right", toSide: "left" },
      { from: "create-invoice", to: "invoices", fromSide: "right", toSide: "left" },
      { from: "invoices", to: "receive-payment", fromSide: "right", toSide: "left" },
      { from: "receive-payment", to: "ar-aging", fromSide: "right", toSide: "left" },
      // A credit note is raised against an invoice — a branch off the
      // invoice, not a step before payment.
      { from: "invoices", to: "credit-notes", fromSide: "top", toSide: "top" },
    ],
  },
  {
    id: "employees",
    label: "Employees",
    accentVar: "var(--info)",
    nodes: [
      { id: "employees", label: "Employees", icon: UserCheck, path: "/payroll/employees", moduleId: "/payroll/employees", col: 1 },
      { id: "enter-time", label: "Enter Time", icon: Clock, path: null, moduleId: "/payroll/enter-time", col: 2 },
      { id: "run-payroll", label: "Run Payroll", icon: DollarSign, path: "/payroll/runs", moduleId: "/payroll/runs", col: 3 },
      { id: "payroll-liabilities", label: "EPF / ETF / APIT", icon: AlertTriangle, path: "/payroll/liabilities", moduleId: "/payroll/liabilities", col: 4 },
    ],
    edges: [
      { from: "employees", to: "enter-time", fromSide: "right", toSide: "left" },
      { from: "enter-time", to: "run-payroll", fromSide: "right", toSide: "left" },
      { from: "run-payroll", to: "payroll-liabilities", fromSide: "right", toSide: "left" },
    ],
  },
  {
    // Cash: two chains. Bank -> petty cash float -> replenishment, and
    // cheque payment -> bank statement -> reconciliation.
    id: "banking",
    label: "Banking",
    accentVar: "var(--flow-banking)",
    nodes: [
      { id: "bank-cards", label: "Bank & Cards", icon: Landmark, path: "/accounting/bank-accounts", moduleId: "/accounting/bank-accounts", col: 1 },
      { id: "petty-cash", label: "Petty Cash", icon: Coins, path: "/banking/petty-cash", moduleId: "/banking/petty-cash", col: 2 },
      { id: "replenishments", label: "Replenish Float", icon: RefreshCw, path: "/banking/petty-cash/replenishments", moduleId: "/banking/petty-cash/replenishments", col: 3 },
      { id: "write-checks", label: "Write Checks", icon: FileText, path: "/banking/write-checks", moduleId: "/banking/write-checks", col: 4 },
      { id: "statement-import", label: "Import Statement", icon: FileSpreadsheet, path: "/banking/statement-import", moduleId: "/banking/statement-import", col: 5 },
      { id: "reconcile", label: "Reconcile", icon: CheckCheck, path: "/banking/reconciliation", moduleId: "/banking/reconciliation", col: 6, emphasis: true },
    ],
    edges: [
      // Imprest system: the bank funds the float, vouchers spend it, a
      // replenishment from the bank restores it.
      { from: "bank-cards", to: "petty-cash", fromSide: "right", toSide: "left" },
      { from: "petty-cash", to: "replenishments", fromSide: "right", toSide: "left" },
      // Payments drawn on the bank clear through the statement, which is
      // imported and reconciled to the ledger.
      { from: "write-checks", to: "statement-import", fromSide: "right", toSide: "left" },
      { from: "statement-import", to: "reconcile", fromSide: "right", toSide: "left" },
    ],
  },
  {
    // Record-to-report: chart of accounts and the fixed asset register are
    // the master data; depreciation (IAS 16) and manual entries post through
    // journals into the general ledger, the trial balance proves debits =
    // credits, the statements (IAS 1) are drawn from it, and the period is
    // closed so nothing posts into it afterwards.
    id: "accounting",
    label: "Accounting",
    accentVar: "var(--flow-accounting)",
    nodes: [
      { id: "coa", label: "Chart of Accounts", icon: BookOpen, path: "/accounting/accounts", moduleId: "/accounting/accounts", col: 1 },
      { id: "asset-register", label: "Fixed Assets", icon: Warehouse, path: "/assets/register", moduleId: "/assets/register", col: 3 },
      { id: "depreciation", label: "Depreciation", icon: TrendingDown, path: "/assets/depreciation", moduleId: "/assets/depreciation", col: 4 },
      { id: "journal-entries", label: "Journal Entries", icon: FileText, path: "/accounting/journals", moduleId: "/accounting/journals", col: 5 },
      { id: "general-ledger", label: "General Ledger", icon: Receipt, path: "/accounting/ledger", moduleId: "/accounting/ledger", col: 6 },
      { id: "trial-balance", label: "Trial Balance", icon: Scale, path: "/accounting/trial-balance", moduleId: "/accounting/trial-balance", col: 7 },
      { id: "financial-statements", label: "Financial Statements", icon: BarChart3, path: "/reports/financial", moduleId: "/reports/financial", col: 8, emphasis: true },
      { id: "fiscal-periods", label: "Close Period", icon: CalendarCheck, path: "/accounting/fiscal-periods", moduleId: "/accounting/fiscal-periods", col: 9 },
    ],
    edges: [
      { from: "coa", to: "asset-register", fromSide: "right", toSide: "left" },
      { from: "asset-register", to: "depreciation", fromSide: "right", toSide: "left" },
      { from: "depreciation", to: "journal-entries", fromSide: "right", toSide: "left" },
      { from: "journal-entries", to: "general-ledger", fromSide: "right", toSide: "left" },
      { from: "general-ledger", to: "trial-balance", fromSide: "right", toSide: "left" },
      { from: "trial-balance", to: "financial-statements", fromSide: "right", toSide: "left" },
      { from: "financial-statements", to: "fiscal-periods", fromSide: "right", toSide: "left" },
    ],
  },
];

// The operational bands (purchases, sales, payroll) run in parallel — none
// feeds the next — so the only always-on cross-band line is the control
// that gates the books: the bank must be reconciled before the trial
// balance is relied on and the period closed.
export const CROSS_BAND_EDGES: WorkflowEdge[] = [
  { from: "reconcile", to: "trial-balance", fromSide: "bottom", toSide: "top", weight: "trunk" },
];

// Secondary links, drawn only while hovering an endpoint so the default view
// stays clean. Settlement: bill payments, customer receipts and statutory
// remittances clear through the bank and are matched in the reconciliation.
// Posting: each subledger posts to the general ledger, as does an imported
// statement. Capital bills go to the asset register (IAS 16).
export const REVEAL_EDGES: WorkflowEdge[] = [
  { from: "pay-bills", to: "reconcile", fromSide: "bottom", toSide: "top", weight: "reveal" },
  { from: "receive-payment", to: "reconcile", fromSide: "bottom", toSide: "top", weight: "reveal" },
  { from: "payroll-liabilities", to: "reconcile", fromSide: "bottom", toSide: "top", weight: "reveal" },
  { from: "enter-bills", to: "asset-register", fromSide: "bottom", toSide: "top", weight: "reveal" },
  { from: "enter-bills", to: "general-ledger", fromSide: "bottom", toSide: "top", weight: "reveal" },
  { from: "create-invoice", to: "general-ledger", fromSide: "bottom", toSide: "top", weight: "reveal" },
  { from: "run-payroll", to: "general-ledger", fromSide: "bottom", toSide: "top", weight: "reveal" },
  { from: "statement-import", to: "general-ledger", fromSide: "bottom", toSide: "top", weight: "reveal" },
];
