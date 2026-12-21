import { supabase } from "@/integrations/supabase/client";
import { formatGazetteDate } from "@/lib/gazetteFormat";
import { itemCellLines } from "@/lib/pdfTheme";

export interface TaxInvoiceLine {
  /** Product SKU when the line is a catalogue item — the gazette's optional "Reference". */
  reference: string;
  description: string;
  /** "Goods" when the line is a stocked/non-service product, else "Service". */
  nature: "Goods" | "Service";
  qty: number;
  /** VAT-exclusive price per unit, in LKR. */
  unitPrice: number;
  /**
   * Decimals `unitPrice` must print with for `qty × unitPrice` to reproduce
   * `amountExVat` to the cent. 2 for almost every line; more when a discount
   * or an inclusive-price back-out leaves a non-terminating quotient.
   */
  unitPriceDecimals: number;
  /** Value of supply for this line in LKR: everything charged except VAT. */
  amountExVat: number;
}

/** One VAT rate charged on this invoice, with the supply it was charged on. */
export interface VatBand {
  /** Percentage, e.g. 18 for 18%. 0 covers exempt and zero-rated supply. */
  rate: number;
  base: number;
  vat: number;
}

/**
 * Where this rendering stands in the issue record (`invoices.tax_invoice_*`).
 * - preview:  on screen, never issued — must not be passed off as the document.
 * - view:     on screen, already issued — shows the original issue date.
 * - original: the first download, which is the issue.
 * - copy:     any later download; marked COPY on every page.
 */
export interface TaxInvoiceIssue {
  kind: "preview" | "view" | "original" | "copy";
  copyNo: number;
  /** ISO timestamp of the first issue, or null when never issued. */
  issuedAt: string | null;
}

export interface Party { tin: string; name: string; address: string; phone: string }

export interface TaxInvoiceModel {
  supplier: Party;
  purchaser: { tin: string; name: string; address: string; phone: string };
  invoiceNo: string;
  dateOfInvoice: string; // MM/DD/YYYY
  dateOfSupply: string; // MM/DD/YYYY
  placeOfSupply: string;
  additionalInfo: string;
  modeOfPayment: string;
  /** Items table header: "Description of Goods" | "...Services" | "...Goods or Services". */
  descriptionHeader: string;
  lines: TaxInvoiceLine[];
  totalValueOfSupply: number;
  /** The rate(s) charged. Always at least one band, so a rate is always stated. */
  vatBands: VatBand[];
  vatAmount: number;
  totalIncludingVat: number;
  totalInWords: string;
  currency: string; // 'LKR' — the gazette table is denominated in Rs.
  /**
   * True only for legacy header-tax invoices whose per-line VAT cannot be
   * recovered exactly; the line column is then apportioned from the header and
   * says so on the face of the document.
   */
  apportioned: boolean;
  issue: TaxInvoiceIssue;
}

// ── Gazette 2481/22 field rules ─────────────────────────────────────────

/** §2.1(a), §3.1(a): a TIN is nine digits issued by the Commissioner General. */
export const TIN_RE = /^\d{9}$/;
export const isValidTin = (tin: string | null | undefined): boolean => TIN_RE.test((tin || "").trim());

/** The date 2481/22 took effect, as amended by 2500/106. */
export const GAZETTE_EFFECTIVE_FROM = "2026-10-01";

/** §4.1(a): YYMMM_QQQQ_XXXXX — underscores, QQQQ 1–15 alphanumerics, XXXXX digits only. */
export const GAZETTE_SERIAL_RE = /^[0-9]{2}[A-Z]{3}_[A-Za-z0-9]{1,15}_[0-9]+$/;
const MONTHS = ["JAN", "FEB", "MAR", "APR", "MAY", "JUN", "JUL", "AUG", "SEP", "OCT", "NOV", "DEC"];

/**
 * Why `serial` is not a valid gazette invoice number for an invoice issued on
 * `issueDateIso` (YYYY-MM-DD), or null when it is. Invoices issued before the
 * gazette took effect are not held to it.
 */
export function gazetteSerialError(serial: string, issueDateIso: string): string | null {
  const s = (serial || "").trim();
  if (!issueDateIso || issueDateIso.slice(0, 10) < GAZETTE_EFFECTIVE_FROM) return null;
  if (s.length > 40) return `Invoice number ${s} is longer than the 40 characters the gazette allows.`;
  if (!GAZETTE_SERIAL_RE.test(s)) {
    return `Invoice number ${s} is not in the gazette format YYMMM_QQQQ_XXXXX (e.g. 26JUL_BR03_1).`;
  }
  const expected = issueDateIso.slice(2, 4) + MONTHS[Number(issueDateIso.slice(5, 7)) - 1];
  if (s.slice(0, 5) !== expected) {
    return `Invoice number ${s} is stamped ${s.slice(0, 5)} but the invoice is dated ${formatGazetteDate(issueDateIso)} (expected ${expected}).`;
  }
  return null;
}

export type VatTreatment = "standard" | "zero_rated" | "exempt";

/** What the statutory check needs to know about one line's supply. */
export interface SupplyLineCheck {
  label: string;
  /** vat_treatment of every output VAT code applied to the line (via its code, its group, or the posted ledger). */
  treatments: (VatTreatment | null | undefined)[];
  /** Pre-tax-engine line carrying a legacy `taxes` rate, or a line covered by apportioned header VAT. */
  legacyTaxed: boolean;
}

/**
 * §4.2: "The tax invoice shall exclusively include goods or services only that
 * are subject to VAT." Exempt lines and lines carrying no VAT code at all are
 * refused; zero-rated supply is subject to VAT (at 0%) and is allowed.
 */
export function supplyLinesError(lines: SupplyLineCheck[], docLabel = "tax invoice"): string | null {
  const exempt = lines.filter((l) => l.treatments.includes("exempt")).map((l) => l.label);
  const untaxed = lines
    .filter((l) => !l.treatments.includes("exempt") && !l.treatments.some(Boolean) && !l.legacyTaxed)
    .map((l) => l.label);
  const list = (xs: string[]) => xs.map((x) => `"${x}"`).join(", ");
  if (exempt.length) {
    return `A ${docLabel} may only list supplies subject to VAT. Exempt line(s): ${list(exempt)}. ` +
      "Put exempt supplies on a separate invoice.";
  }
  if (untaxed.length) {
    return `A ${docLabel} may only list supplies subject to VAT. Line(s) with no VAT code: ${list(untaxed)}. ` +
      "Apply a VAT code (zero-rated if applicable) or move them to a separate invoice.";
  }
  return null;
}

/** Collect the VAT treatments that apply to a line from its own code, its group's members and its ledger rows. */
export function lineTreatments(
  it: {
    tax_codes?: { tax_type?: string | null; vat_treatment?: string | null } | null;
    tax_groups?: { tax_group_members?: { tax_codes?: { tax_type?: string | null; vat_treatment?: string | null } | null }[] | null } | null;
  },
  rows: { tax_codes?: { tax_type?: string | null; vat_treatment?: string | null } | null }[] = [],
): (VatTreatment | null)[] {
  const codes = [
    it.tax_codes,
    ...(it.tax_groups?.tax_group_members || []).map((m) => m.tax_codes),
    ...rows.map((r) => r.tax_codes),
  ];
  return codes
    .filter((c) => c?.tax_type === "VAT")
    .map((c) => (c?.vat_treatment as VatTreatment | null) ?? null);
}

/**
 * The supplier half of every statutory VAT document: the registration gate
 * and the supplier's particulars. Throws TaxInvoiceError when the tenant may
 * not issue one on `supplyDateIso`.
 */
export async function loadSupplier(tenantId: string, supplyDateIso: string, docLabel = "Tax Invoice"): Promise<Party> {
  const [{ data: tenant }, { data: profile }] = await Promise.all([
    supabase.from("tenants").select("company_name, tax_id, address, phone").eq("id", tenantId).maybeSingle(),
    supabase
      .from("tenant_tax_profiles")
      .select("is_vat_registered, vat_registered_from, tin")
      .eq("tenant_id", tenantId)
      .maybeSingle(),
  ]);

  const tin = (profile?.tin || tenant?.tax_id || "").trim();
  if (!profile?.is_vat_registered) {
    throw new TaxInvoiceError(
      `Your company is not marked VAT registered (Settings → Tax → Tax Profile). Only a registered person may issue a ${docLabel}.`
    );
  }
  if (profile.vat_registered_from && supplyDateIso && supplyDateIso < profile.vat_registered_from) {
    throw new TaxInvoiceError(
      `The supply date (${formatGazetteDate(supplyDateIso)}) is before your VAT registration took effect (${formatGazetteDate(profile.vat_registered_from)}).`
    );
  }
  if (!tin) {
    throw new TaxInvoiceError(
      `Your company TIN is not set (Settings → Tax → Tax Profile). A ${docLabel} must carry the supplier's TIN.`
    );
  }
  if (!isValidTin(tin)) {
    throw new TaxInvoiceError(
      `Your company TIN "${tin}" is not a 9-digit TIN (Settings → Tax → Tax Profile).`
    );
  }
  return { tin, name: tenant?.company_name || "", address: tenant?.address || "", phone: tenant?.phone || "" };
}

/** The purchaser half: refuses a missing or malformed TIN (§3.1(a) — not optional). */
export function purchaserParty(customer: any, docLabel = "Tax Invoice"): Party {
  const tin = String(customer?.tin || "").trim();
  const name = customer?.name || "the customer";
  if (!tin) {
    throw new TaxInvoiceError(
      `${name} has no TIN. A ${docLabel} must carry the purchaser's 9-digit TIN — add it on the customer record.`
    );
  }
  if (!isValidTin(tin)) {
    throw new TaxInvoiceError(
      `${name}'s TIN "${tin}" is not a 9-digit TIN — correct it on the customer record.`
    );
  }
  return {
    tin,
    name: customer?.name || "",
    address: customer?.address || "",
    phone: customer?.phone || customer?.mobile || "",
  };
}

// ── Amount in words (Sri Lankan Rupees and cents) ──────────────────────
const ONES = [
  "", "One", "Two", "Three", "Four", "Five", "Six", "Seven", "Eight", "Nine",
  "Ten", "Eleven", "Twelve", "Thirteen", "Fourteen", "Fifteen", "Sixteen",
  "Seventeen", "Eighteen", "Nineteen",
];
const TENS = ["", "", "Twenty", "Thirty", "Forty", "Fifty", "Sixty", "Seventy", "Eighty", "Ninety"];

function threeDigitsToWords(n: number): string {
  let out = "";
  if (n >= 100) {
    out += ONES[Math.floor(n / 100)] + " Hundred";
    n %= 100;
    if (n) out += " ";
  }
  if (n >= 20) {
    out += TENS[Math.floor(n / 10)];
    if (n % 10) out += " " + ONES[n % 10];
  } else if (n > 0) {
    out += ONES[n];
  }
  return out;
}

function integerToWords(n: number): string {
  if (n === 0) return "Zero";
  const units = [
    { value: 10000000, name: "Crore" },
    { value: 100000, name: "Lakh" },
    { value: 1000, name: "Thousand" },
    { value: 1, name: "" },
  ];
  let out = "";
  let rest = n;
  for (const u of units) {
    if (rest >= u.value) {
      const count = Math.floor(rest / u.value);
      rest %= u.value;
      // The crore chunk is the only one that can itself exceed three digits
      // (100 crore and up), so it recurses; the rest are three digits by
      // construction.
      const chunk = count > 999 ? integerToWords(count) : threeDigitsToWords(count);
      out += (out ? " " : "") + chunk + (u.name ? " " + u.name : "");
    }
  }
  return out.trim();
}

export function amountInWords(amount: number): string {
  const rounded = Math.round(amount * 100) / 100;
  const rupees = Math.floor(rounded);
  const cents = Math.round((rounded - rupees) * 100);
  const rupeeWords = integerToWords(rupees);
  let result = `${rupeeWords} Rupee${rupees === 1 ? "" : "s"}`;
  if (cents > 0) {
    result += ` and ${integerToWords(cents)} Cent${cents === 1 ? "" : "s"}`;
  }
  return result + " Only";
}

/** `18`, `7.5`, `2.04` — a rate with no trailing zeros, for the VAT Amount label. */
export function formatRate(rate: number): string {
  const r = Math.round((Number(rate) || 0) * 10000) / 10000;
  return `${Number(r.toFixed(4))}%`;
}

const r2 = (n: number) => Math.round((Number(n) || 0) * 100) / 100;

/**
 * The unit price to print and how many decimals it needs. The Amount column is
 * the figure that must foot to the total, so the unit price is widened until
 * `qty × unitPrice` reproduces it rather than being silently rounded away.
 */
export function unitPriceFor(amountExVat: number, qty: number): { unitPrice: number; decimals: number } {
  if (!qty) return { unitPrice: amountExVat, decimals: 2 };
  for (const dp of [2, 3, 4, 6]) {
    const v = Number((amountExVat / qty).toFixed(dp));
    if (Math.abs(v * qty - amountExVat) < 0.005) return { unitPrice: v, decimals: dp };
  }
  return { unitPrice: r2(amountExVat / qty), decimals: 2 };
}

/** Collapse per-line VAT into one band per distinct rate, largest supply first. */
function buildBands(per: { rate: number; base: number; vat: number }[]): VatBand[] {
  const byRate = new Map<string, VatBand>();
  for (const p of per) {
    // Rates are compared at 4dp so 18 and 18.0000 are one band.
    const key = (Math.round(p.rate * 10000) / 10000).toFixed(4);
    const band = byRate.get(key) || { rate: Number(key), base: 0, vat: 0 };
    band.base = r2(band.base + p.base);
    band.vat = r2(band.vat + p.vat);
    byRate.set(key, band);
  }
  const bands = [...byRate.values()].filter((b) => b.base !== 0 || b.vat !== 0);
  bands.sort((a, b) => b.base - a.base);
  return bands.length ? bands : [{ rate: 0, base: 0, vat: 0 }];
}

/** The subset of an invoice line the figure engine needs. */
export interface TaxLineInput {
  id: string;
  quantity?: number | string | null;
  unit_price?: number | string | null;
  discount_amount?: number | string | null;
  is_tax_inclusive?: boolean | null;
  tax_id?: string | null;
  taxes?: { tax_rate?: number | string | null } | null;
}

/** The subset of a posted `tax_transactions` row the figure engine needs. */
export interface TaxTxnInput {
  source_line_id: string | null;
  base_amount: number | string;
  tax_amount: number | string;
  rate_applied?: number | string | null;
  tax_codes?: { tax_type?: string | null; collection_mode?: string | null } | null;
}

export interface LineFigures {
  /** Value of supply for the line in LKR: everything charged except VAT. */
  amountExVat: number;
  vat: number;
  /** Percentage actually applied to this line. */
  rate: number;
}

/** A cent of drift is rounding; more than that is a real disagreement. */
export const RECONCILE_TOLERANCE = 0.05;

export class TaxInvoiceError extends Error {}

/**
 * Per-line VAT-exclusive value, VAT and rate, in LKR.
 *
 * Figures come from the posted tax sub-ledger (`txns`) — the same rows that
 * reach the VAT return and the GL — so the document can never state something
 * the ledger does not. Invoices posted before the tax engine fall back to the
 * line's own tax rate, and only a legacy header-tax invoice that cannot be
 * reconstructed at all is apportioned from the header.
 *
 * Throws when engine figures fail to reconcile to the posted invoice, because
 * printing an unreconciled statutory document is worse than printing none.
 */
export function computeTaxInvoiceFigures(args: {
  items: TaxLineInput[];
  txns: TaxTxnInput[];
  subtotal: number;
  taxAmount: number;
  totalAmount: number;
  fx?: number;
}): { lines: LineFigures[]; apportioned: boolean } {
  const { items, txns } = args;
  const fx = Number(args.fx) || 1;

  const ledgerRows = rowsByLine(txns || []);

  /** Line value in the document's own currency, before any tax treatment. */
  const rawOf = (it: TaxLineInput) =>
    Math.max(0, r2((Number(it.quantity) || 0) * (Number(it.unit_price) || 0) - (Number(it.discount_amount) || 0)));

  /**
   * Exact figures from the sub-ledger. The lowest base across a line's rows is
   * the net revenue the engine computed; a compound code (VAT charged on SSCL)
   * carries a larger base. Everything charged that is not VAT — SSCL and the
   * like — is part of the value of supply, so it is added back. Withholding is
   * not a charge to the customer and never is.
   */
  const fromLedger = (rows: TaxTxnInput[]): LineFigures => {
    const net = Math.min(...rows.map((t) => Number(t.base_amount) || 0));
    let vat = 0;
    let otherOutputTax = 0;
    for (const t of rows) {
      const code = t.tax_codes || {};
      const amt = Number(t.tax_amount) || 0;
      if (code.tax_type === "VAT") vat += amt;
      else if (code.collection_mode === "output") otherOutputTax += amt;
    }
    const amountExVat = r2(net + otherOutputTax);
    vat = r2(vat);
    // The rate the ledger recorded when a single VAT code was applied, derived
    // when several compounded onto one line.
    const vatRows = rows.filter((t) => t.tax_codes?.tax_type === "VAT");
    const rate =
      vatRows.length === 1
        ? Number(vatRows[0].rate_applied) || 0
        : amountExVat > 0
          ? (vat / amountExVat) * 100
          : 0;
    return { amountExVat, vat, rate };
  };

  /** Legacy lines: back the rate out of the line's own `taxes` row. */
  const fromLegacyRate = (it: TaxLineInput): LineFigures => {
    const raw = rawOf(it) * fx;
    const rate = Number(it.taxes?.tax_rate);
    // No tax on this line at all — exempt or zero-rated supply.
    if (!it.tax_id || !Number.isFinite(rate)) return { amountExVat: r2(raw), vat: 0, rate: 0 };
    if (it.is_tax_inclusive) {
      const net = r2(raw / (1 + rate / 100));
      return { amountExVat: net, vat: r2(raw - net), rate };
    }
    return { amountExVat: r2(raw), vat: r2((raw * rate) / 100), rate };
  };

  const hasLedger = ledgerRows.size > 0;
  let lines: LineFigures[] = items.map((it) => {
    const rows = ledgerRows.get(it.id);
    if (rows && rows.length) return fromLedger(rows);
    // With a ledger present, a line without a row carried no tax: its raw
    // value is the whole supply.
    if (hasLedger) return { amountExVat: r2(rawOf(it) * fx), vat: 0, rate: 0 };
    return fromLegacyRate(it);
  });

  const headerSubtotal = r2(Number(args.subtotal || 0) * fx);
  const headerTax = r2(Number(args.taxAmount || 0) * fx);
  const headerTotal = r2(Number(args.totalAmount || 0) * fx);

  const sum = (f: (c: LineFigures) => number) => r2(lines.reduce((s, c) => s + f(c), 0));

  // The value of supply plus VAT must equal what the customer was actually
  // billed. `tax_amount` is NOT the same test: on a compound invoice it also
  // carries SSCL, which belongs inside the value of supply, not beside it.
  const totalOk = () =>
    Math.abs(r2(sum((c) => c.amountExVat) + sum((c) => c.vat)) - headerTotal) <= RECONCILE_TOLERANCE;
  // Legacy invoices carry exactly one flat tax, so there the header tax figure
  // is a second, independent check on the reconstruction.
  const legacyTaxOk = () => Math.abs(sum((c) => c.vat) - headerTax) <= RECONCILE_TOLERANCE;

  if (hasLedger) {
    if (totalOk()) return { lines, apportioned: false };
    throw new TaxInvoiceError(
      "This invoice's line VAT does not reconcile to its posted total. Re-post the invoice before issuing a tax invoice."
    );
  }
  if (totalOk() && legacyTaxOk()) return { lines, apportioned: false };

  // Legacy header-level tax with no recoverable line detail: apportion the
  // stored subtotal across the lines by value and state one effective rate.
  const weights = items.map((it) => rawOf(it) * fx);
  const wSum = r2(weights.reduce((s, w) => s + w, 0));
  const scale = wSum > 0 ? headerSubtotal / wSum : 1;
  const effRate = headerSubtotal > 0 ? (headerTax / headerSubtotal) * 100 : 0;
  lines = weights.map((w) => {
    const amountExVat = r2(w * scale);
    return { amountExVat, vat: r2((amountExVat * effRate) / 100), rate: effRate };
  });
  // Push both residuals onto the largest line so the columns foot exactly.
  if (lines.length > 0) {
    let idx = 0;
    for (let i = 1; i < lines.length; i++) if (lines[i].amountExVat > lines[idx].amountExVat) idx = i;
    lines[idx].amountExVat = r2(lines[idx].amountExVat + (headerSubtotal - sum((c) => c.amountExVat)));
    lines[idx].vat = r2(lines[idx].vat + (headerTax - sum((c) => c.vat)));
  }
  return { lines, apportioned: true };
}

/** Rows of the posted tax sub-ledger, as both documents read them. */
const TXN_SELECT =
  "source_line_id, base_amount, tax_amount, rate_applied, tax_codes(tax_type, collection_mode, vat_treatment)";
/** Line select shared by invoice and credit-note lines: product, own code, group members. */
const LINE_TAX_SELECT =
  "products(type, sku, name), tax_codes(tax_type, vat_treatment), " +
  "tax_groups(tax_group_members(tax_codes(tax_type, vat_treatment)))";

/** Turn engine figures + source lines into printed lines and the items-column header. */
export function buildDocumentLines(items: any[], figures: LineFigures[]): {
  lines: TaxInvoiceLine[];
  descriptionHeader: string;
} {
  const lines: TaxInvoiceLine[] = items.map((it, i) => {
    const qty = Number(it.quantity) || 0;
    const { amountExVat } = figures[i];
    const { unitPrice, decimals } = unitPriceFor(amountExVat, qty);
    // A line is a Service when it has no linked product (ad-hoc service line)
    // or the linked product is itself a service type; otherwise it is Goods.
    const isService = !it.product_id || it.products?.type === "service";
    return {
      reference: it.products?.sku || "",
      description: itemCellLines(it.products?.name || "", it.description || "").join("\n"),
      nature: (isService ? "Service" : "Goods") as "Goods" | "Service",
      qty,
      unitPrice,
      unitPriceDecimals: decimals,
      amountExVat,
    };
  });
  // The items-column header reflects what the document actually contains:
  // only goods, only services, or both (the full gazette wording).
  const hasGoods = lines.some((l) => l.nature === "Goods");
  const hasService = lines.some((l) => l.nature === "Service");
  const descriptionHeader =
    hasGoods && !hasService ? "Description of Goods"
      : hasService && !hasGoods ? "Description of Services"
      : "Description of Goods or Services";
  return { lines, descriptionHeader };
}

/** Totals and bands for a set of line figures. */
export function summarise(figures: LineFigures[]) {
  const totalValueOfSupply = r2(figures.reduce((s, c) => s + c.amountExVat, 0));
  const vatAmount = r2(figures.reduce((s, c) => s + c.vat, 0));
  const totalIncludingVat = r2(totalValueOfSupply + vatAmount);
  return {
    totalValueOfSupply,
    vatAmount,
    totalIncludingVat,
    vatBands: buildBands(figures.map((c) => ({ rate: c.rate, base: c.amountExVat, vat: c.vat }))),
    totalInWords: amountInWords(totalIncludingVat),
  };
}

/** Per-line ledger rows, keyed by source line id. */
export function rowsByLine<T extends { source_line_id: string | null }>(txns: T[]): Map<string, T[]> {
  const m = new Map<string, T[]>();
  for (const t of txns) {
    if (!t.source_line_id) continue;
    const arr = m.get(t.source_line_id) || [];
    arr.push(t);
    m.set(t.source_line_id, arr);
  }
  return m;
}

/** A label for a line in error messages: description, product name, or its position. */
const lineLabel = (it: any, i: number) =>
  String(it.description || it.products?.name || `Line ${i + 1}`).split("\n")[0].slice(0, 60);

/**
 * Load every field the statutory VAT tax invoice needs (IRD Gazette 2481/22,
 * Annexure I, effective 1 Oct 2026 per amendment 2500/106) and derive the
 * VAT-exclusive line figures the gazette table requires. The arithmetic lives
 * in `computeTaxInvoiceFigures`; this function is the data access and the
 * statutory gate around it.
 *
 * Throws rather than rendering when the supplier may not lawfully issue a tax
 * invoice, when a mandatory field is missing or malformed, when a line is not a
 * supply subject to VAT, or when the figures do not reconcile.
 *
 * Loading never issues: `issue.kind` is "preview" or "view". Issuing is
 * `issue_tax_invoice()`, called by the download.
 */
export async function loadTaxInvoice(invoiceId: string, tenantId: string): Promise<TaxInvoiceModel> {
  const { data: invoice, error: invErr } = await supabase
    .from("invoices")
    .select(`*, customers(*), invoice_items(*, taxes(tax_rate), ${LINE_TAX_SELECT})`)
    .eq("id", invoiceId)
    .eq("tenant_id", tenantId)
    .single();
  if (invErr || !invoice) throw new Error(invErr?.message || "Invoice not found");

  const inv: any = invoice;

  // ── A tax invoice is a statutory document: it may only be raised for a
  // posted supply, by a registered person, on a date they were registered.
  if (inv.status === "draft") {
    throw new TaxInvoiceError("This invoice is still a draft. Post it before issuing a tax invoice.");
  }
  if (inv.status === "voided") {
    throw new TaxInvoiceError("This invoice has been voided — a tax invoice cannot be issued for it.");
  }

  const dateOfSupplyIso: string = inv.date_of_supply || inv.issue_date;
  const supplier = await loadSupplier(tenantId, dateOfSupplyIso);
  const purchaser = purchaserParty(inv.customers);

  const serialErr = gazetteSerialError(inv.invoice_number || "", inv.issue_date);
  if (serialErr) throw new TaxInvoiceError(serialErr);

  const items: any[] = [...(inv.invoice_items || [])].sort(
    (a, b) => (Number(a.sort_order) || 0) - (Number(b.sort_order) || 0)
  );
  if (items.length === 0) throw new TaxInvoiceError("This invoice has no lines.");

  // Gazette figures are in Rs.; a foreign-currency invoice is translated at the
  // rate it posted with, which is the rate the GL and the VAT return used.
  const fx = Number(inv.exchange_rate) || 1;
  const docCurrency: string = inv.currency || "LKR";

  // ── Posted tax sub-ledger: the authoritative per-line VAT ────────────
  const { data: txns } = await supabase
    .from("tax_transactions")
    .select(TXN_SELECT)
    .eq("tenant_id", tenantId)
    .eq("source_type", "invoice")
    .eq("source_id", invoiceId)
    .eq("direction", "output")
    .eq("is_reversed", false)
    .is("reversal_of_id", null);
  const byLine = rowsByLine((txns || []) as any[]);

  const { lines: figures, apportioned } = computeTaxInvoiceFigures({
    items,
    txns: (txns || []) as any,
    subtotal: Number(inv.subtotal || 0),
    taxAmount: Number(inv.tax_amount || 0),
    totalAmount: Number(inv.total_amount || 0),
    fx,
  });

  // §4.2 — only supplies subject to VAT. An apportioned legacy invoice spreads
  // its header VAT over every line, so each line counts as taxed when there is any.
  const supplyErr = supplyLinesError(
    items.map((it, i) => ({
      label: lineLabel(it, i),
      treatments: lineTreatments(it, byLine.get(it.id) || []),
      legacyTaxed: apportioned ? Number(inv.tax_amount || 0) > 0 : !!it.tax_id && it.taxes?.tax_rate != null,
    }))
  );
  if (supplyErr) throw new TaxInvoiceError(supplyErr);

  const { lines, descriptionHeader } = buildDocumentLines(items, figures);

  const notes: string[] = [];
  if (inv.notes) notes.push(String(inv.notes));
  if (docCurrency !== "LKR") {
    notes.push(`Invoiced in ${docCurrency}; converted at 1 ${docCurrency} = LKR ${fx.toFixed(4)}.`);
  }
  if (apportioned) {
    notes.push("Line values apportioned from the invoice total (legacy header-level tax).");
  }

  return {
    supplier,
    purchaser,
    invoiceNo: inv.invoice_number || "",
    dateOfInvoice: formatGazetteDate(inv.issue_date),
    dateOfSupply: formatGazetteDate(dateOfSupplyIso),
    placeOfSupply: inv.place_of_supply || "",
    additionalInfo: notes.join(" "),
    modeOfPayment: inv.mode_of_payment || "",
    descriptionHeader,
    lines,
    ...summarise(figures),
    currency: "LKR",
    apportioned,
    issue: {
      kind: inv.tax_invoice_issued_at ? "view" : "preview",
      copyNo: Number(inv.tax_invoice_copy_count) || 0,
      issuedAt: inv.tax_invoice_issued_at || null,
    },
  };
}

/**
 * Record the issue (first call) or a copy (later calls) and return the model
 * marked accordingly. Call only after `loadTaxInvoice` has passed every check.
 */
export async function issueTaxInvoice(model: TaxInvoiceModel, invoiceId: string): Promise<TaxInvoiceModel> {
  const { data, error } = await supabase.rpc("issue_tax_invoice", { p_invoice_id: invoiceId });
  if (error) throw new TaxInvoiceError(error.message);
  const row = (data || [])[0];
  if (!row) throw new Error("The tax invoice issue was not recorded.");
  return {
    ...model,
    issue: { kind: row.is_copy ? "copy" : "original", copyNo: row.copy_no, issuedAt: row.issued_at },
  };
}
