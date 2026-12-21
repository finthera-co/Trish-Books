import { jsPDF } from "jspdf";
import autoTable from "jspdf-autotable";
import { supabase } from "@/integrations/supabase/client";
import { formatGazetteDate } from "@/lib/gazetteFormat";
import {
  TaxInvoiceError,
  RECONCILE_TOLERANCE,
  computeTaxInvoiceFigures,
  buildDocumentLines,
  summarise,
  rowsByLine,
  lineTreatments,
  supplyLinesError,
  loadSupplier,
  purchaserParty,
  formatRate,
  type Party,
  type TaxInvoiceLine,
  type VatBand,
} from "@/lib/taxInvoiceData";
import {
  PDF_MARGIN,
  baseStyles,
  drawTitle,
  drawItems,
  drawTotals,
  drawFooter,
  vatRows,
  fmt,
} from "@/lib/taxInvoicePdf";

/**
 * Statutory VAT credit note: the only way to correct an issued tax invoice
 * (the invoice itself is locked once issued). It quotes the original tax
 * invoice and states the value of supply and the VAT being reversed, per rate.
 *
 * Content: Gazette 2481/22 prescribes the tax invoice only. The field list here
 * mirrors it plus the original invoice reference and the reason; it has NOT
 * been verified against the VAT Act No. 14 of 2002 text (see 09-tax.md).
 */
export interface VatCreditNoteModel {
  supplier: Party;
  purchaser: Party;
  creditNoteNo: string;
  dateOfCreditNote: string; // MM/DD/YYYY
  originalInvoiceNo: string;
  originalInvoiceDate: string; // MM/DD/YYYY
  reason: string;
  additionalInfo: string;
  descriptionHeader: string;
  lines: TaxInvoiceLine[];
  totalValueOfSupply: number;
  vatBands: VatBand[];
  vatAmount: number;
  totalIncludingVat: number;
  totalInWords: string;
}

const TXN_SELECT =
  "source_id, source_line_id, base_amount, tax_amount, rate_applied, tax_codes(tax_type, collection_mode, vat_treatment)";
const LINE_TAX_SELECT =
  "products(type, sku, name), tax_codes(tax_type, vat_treatment), " +
  "tax_groups(tax_group_members(tax_codes(tax_type, vat_treatment)))";

const r2 = (n: number) => Math.round((Number(n) || 0) * 100) / 100;
const rateKey = (r: number | string | null | undefined) => (Math.round((Number(r) || 0) * 10000) / 10000).toFixed(4);

/**
 * VAT left on the invoice per rate after every posted credit note against it.
 * Negative means the credit notes reverse more VAT at that rate than the
 * invoice charged — refused.
 */
export function vatRemainingByRate(
  invoiceRows: { tax_amount: number | string; rate_applied?: number | string | null; tax_codes?: { tax_type?: string | null } | null }[],
  creditRows: { tax_amount: number | string; rate_applied?: number | string | null; tax_codes?: { tax_type?: string | null } | null }[],
): Map<string, number> {
  const m = new Map<string, number>();
  for (const t of [...invoiceRows, ...creditRows]) {
    if (t.tax_codes?.tax_type !== "VAT") continue;
    const k = rateKey(t.rate_applied);
    m.set(k, r2((m.get(k) || 0) + (Number(t.tax_amount) || 0)));
  }
  return m;
}

export async function loadVatCreditNote(creditNoteId: string, tenantId: string): Promise<VatCreditNoteModel> {
  const { data, error } = await supabase
    .from("ar_credit_notes")
    .select(
      `*, customers(*), invoices(id, invoice_number, issue_date, status, tax_invoice_issued_at), ` +
      `ar_credit_note_items(*, ${LINE_TAX_SELECT})`
    )
    .eq("id", creditNoteId)
    .eq("tenant_id", tenantId)
    .single();
  if (error || !data) throw new Error(error?.message || "Credit note not found");
  const cn: any = data;

  if (cn.status !== "posted") {
    throw new TaxInvoiceError(`This credit note is ${cn.status}. Only a posted credit note can be issued as a VAT credit note.`);
  }
  const inv = cn.invoices;
  if (!inv) {
    throw new TaxInvoiceError(
      "This credit note isn't linked to an invoice. A VAT credit note must quote the tax invoice it corrects."
    );
  }
  if (!inv.tax_invoice_issued_at) {
    throw new TaxInvoiceError(
      `No tax invoice was issued for ${inv.invoice_number}, so there is nothing to correct with a VAT credit note — use the ordinary credit note.`
    );
  }

  const supplier = await loadSupplier(tenantId, cn.credit_date, "VAT Credit Note");
  const purchaser = purchaserParty(cn.customers, "VAT Credit Note");

  const items: any[] = [...(cn.ar_credit_note_items || [])].sort(
    (a, b) => (Number(a.sort_order) || 0) - (Number(b.sort_order) || 0)
  );
  if (items.length === 0) {
    throw new TaxInvoiceError("This credit note has no lines. A VAT credit note must itemise what is being credited.");
  }

  // The credit note's own ledger rows are negative (they reduce output VAT);
  // the document states them as positive amounts credited.
  const { data: ownRows } = await supabase
    .from("tax_transactions")
    .select(TXN_SELECT)
    .eq("tenant_id", tenantId)
    .eq("source_type", "credit_note")
    .eq("source_id", creditNoteId)
    .eq("direction", "output")
    .eq("is_reversed", false)
    .is("reversal_of_id", null);
  const positive = ((ownRows || []) as any[]).map((t) => ({
    ...t,
    base_amount: -Number(t.base_amount || 0),
    tax_amount: -Number(t.tax_amount || 0),
  }));
  const byLine = rowsByLine(positive);

  const fx = Number(cn.exchange_rate) || 1;
  const { lines: figures, apportioned } = computeTaxInvoiceFigures({
    items,
    txns: positive,
    subtotal: Number(cn.subtotal || 0),
    taxAmount: Number(cn.tax_amount || 0),
    totalAmount: Number(cn.amount || 0),
    fx,
  });

  const supplyErr = supplyLinesError(
    items.map((it, i) => ({
      label: String(it.description || it.products?.name || `Line ${i + 1}`).split("\n")[0].slice(0, 60),
      treatments: lineTreatments(it, byLine.get(it.id) || []),
      legacyTaxed: apportioned && Number(cn.tax_amount || 0) > 0,
    })),
    "VAT credit note",
  );
  if (supplyErr) throw new TaxInvoiceError(supplyErr);

  // ── VAT per rate may not go below zero on the original invoice ────────
  const { data: siblings } = await supabase
    .from("ar_credit_notes")
    .select("id")
    .eq("tenant_id", tenantId)
    .eq("invoice_id", inv.id)
    .eq("status", "posted");
  const [{ data: invRows }, { data: cnRows }] = await Promise.all([
    supabase
      .from("tax_transactions")
      .select(TXN_SELECT)
      .eq("tenant_id", tenantId)
      .eq("source_type", "invoice")
      .eq("source_id", inv.id)
      .eq("direction", "output")
      .eq("is_reversed", false)
      .is("reversal_of_id", null),
    supabase
      .from("tax_transactions")
      .select(TXN_SELECT)
      .eq("tenant_id", tenantId)
      .eq("source_type", "credit_note")
      .in("source_id", (siblings || []).map((s: any) => s.id))
      .eq("direction", "output")
      .eq("is_reversed", false)
      .is("reversal_of_id", null),
  ]);
  for (const [k, left] of vatRemainingByRate((invRows || []) as any[], (cnRows || []) as any[])) {
    if (left < -RECONCILE_TOLERANCE) {
      throw new TaxInvoiceError(
        `Credit notes against ${inv.invoice_number} reverse LKR ${fmt(-left).replace("LKR ", "")} more VAT at ${formatRate(Number(k))} than the invoice charged.`
      );
    }
  }

  const { lines, descriptionHeader } = buildDocumentLines(items, figures);
  const notes: string[] = [];
  if ((cn.currency || "LKR") !== "LKR") {
    notes.push(`Credited in ${cn.currency}; converted at 1 ${cn.currency} = LKR ${fx.toFixed(4)}, the original invoice's rate.`);
  }

  return {
    supplier,
    purchaser,
    creditNoteNo: cn.credit_note_number || "",
    dateOfCreditNote: formatGazetteDate(cn.credit_date),
    originalInvoiceNo: inv.invoice_number || "",
    originalInvoiceDate: formatGazetteDate(inv.issue_date),
    reason: cn.reason || "",
    additionalInfo: notes.join(" "),
    descriptionHeader,
    lines,
    ...summarise(figures),
  };
}

export function creditTotalsRows(model: VatCreditNoteModel): { label: string; value: string }[] {
  return [
    { label: "Value of Supply Credited:", value: fmt(model.totalValueOfSupply) },
    ...vatRows(
      model.vatBands,
      model.vatAmount,
      (r) => `VAT Credited (Value of Supply Credited @ ${r}):`,
      (b, r) => `VAT Credited (${b} @ ${r}):`,
      "Total VAT Credited:",
    ),
    { label: "Total Amount Credited including VAT:", value: fmt(model.totalIncludingVat) },
  ];
}

/** A4 vector PDF in the tax invoice's layout, so the pair reads as one set. */
export function buildVatCreditNotePdf(model: VatCreditNoteModel): jsPDF {
  const doc = new jsPDF({ orientation: "portrait", unit: "mm", format: "a4" });
  const usableW = doc.internal.pageSize.getWidth() - PDF_MARGIN * 2;
  const half = usableW / 2;

  const startY = drawTitle(doc, "VAT CREDIT NOTE", null);

  const supplierBlock =
    `Date of Credit Note: ${model.dateOfCreditNote}\n\n` +
    `Supplier's TIN: ${model.supplier.tin}\n` +
    `Supplier's Name: ${model.supplier.name}\n` +
    `Address: ${model.supplier.address}\n` +
    `Telephone No.:* ${model.supplier.phone}`;
  const purchaserBlock =
    `Credit Note No.: ${model.creditNoteNo}\n\n` +
    `Purchaser's TIN: ${model.purchaser.tin}\n` +
    `Purchaser's Name: ${model.purchaser.name}\n` +
    `Address: ${model.purchaser.address}\n` +
    `Telephone No.:* ${model.purchaser.phone}`;

  autoTable(doc, {
    startY,
    margin: { left: PDF_MARGIN, right: PDF_MARGIN },
    theme: "grid",
    styles: baseStyles,
    body: [
      [supplierBlock, purchaserBlock],
      [`Original Tax Invoice No.: ${model.originalInvoiceNo}`, `Date of Original Tax Invoice: ${model.originalInvoiceDate}`],
      [{ content: `Reason for Credit: ${model.reason}`, colSpan: 2 }],
      [{ content: `Additional Information if any:* ${model.additionalInfo}`, colSpan: 2 }],
    ],
    columnStyles: { 0: { cellWidth: half }, 1: { cellWidth: half } },
  });

  const afterItems = drawItems(doc, (doc as any).lastAutoTable.finalY, model.descriptionHeader, model.lines);
  drawTotals(doc, afterItems, creditTotalsRows(model), [`Total Amount in words:* ${model.totalInWords}`]);
  drawFooter(
    doc,
    `Credit Note No.: ${model.creditNoteNo}  ·  Against Tax Invoice No.: ${model.originalInvoiceNo}  ·  Supplier's TIN: ${model.supplier.tin}`,
    "",
  );
  return doc;
}

export async function downloadVatCreditNotePdf(creditNoteId: string, tenantId: string): Promise<void> {
  const model = await loadVatCreditNote(creditNoteId, tenantId);
  const doc = buildVatCreditNotePdf(model);
  const safeNo = (model.creditNoteNo || creditNoteId).replace(/[^\w.-]+/g, "_");
  doc.save(`vat-credit-note-${safeNo}.pdf`);
}
