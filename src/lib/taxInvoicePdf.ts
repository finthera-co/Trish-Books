import { jsPDF } from "jspdf";
import autoTable from "jspdf-autotable";
import {
  loadTaxInvoice,
  issueTaxInvoice,
  formatRate,
  type TaxInvoiceModel,
  type TaxInvoiceIssue,
  type TaxInvoiceLine,
  type VatBand,
} from "@/lib/taxInvoiceData";
import { formatGazetteDate } from "@/lib/gazetteFormat";

// Local LKR formatter — 2 dp with thousands separators. Kept here so the PDF
// renders crisp vector text independent of the on-screen formatCurrency.
export const fmt = (n: number, dp = 2): string =>
  "LKR " + (Number(n) || 0).toLocaleString("en-US", {
    minimumFractionDigits: dp,
    maximumFractionDigits: dp,
  });

const BLACK: [number, number, number] = [0, 0, 0];
export const PDF_MARGIN = 15;

function nextY(doc: jsPDF): number {
  return (doc as any).lastAutoTable.finalY;
}

export const baseStyles = {
  font: "helvetica" as const,
  fontSize: 9,
  cellPadding: 2,
  textColor: BLACK,
  lineColor: BLACK,
  lineWidth: 0.2,
  valign: "top" as const,
};

/** The original issue date, for COPY marks and the on-screen view: MM/DD/YYYY like every gazette date. */
export const issuedOn = (issue: TaxInvoiceIssue): string => (issue.issuedAt ? formatGazetteDate(issue.issuedAt) : "");

/**
 * The mark beside the title. Only a copy carries one on paper; the original is
 * unmarked, as the issued document should be.
 */
export function copyMark(issue: TaxInvoiceIssue): string | null {
  return issue.kind === "copy" ? "COPY" : null;
}

/** Footer line naming the copy and the original issue date. Empty for the original. */
export function copyFooter(issue: TaxInvoiceIssue): string {
  return issue.kind === "copy" ? `Copy ${issue.copyNo} — original issued ${issuedOn(issue)}` : "";
}

/** Bordered, centred title; a copy gets "COPY" to its right. Returns the y below the box. */
export function drawTitle(doc: jsPDF, title: string, mark: string | null): number {
  const pageW = doc.internal.pageSize.getWidth();
  doc.setFont("helvetica", "bold");
  doc.setFontSize(15);
  doc.setTextColor(0, 0, 0);
  const tW = doc.getTextWidth(title);
  const boxW = tW + 24;
  const boxX = (pageW - boxW) / 2;
  const boxY = PDF_MARGIN;
  const boxH = 11;
  doc.setDrawColor(0, 0, 0);
  doc.setLineWidth(0.5);
  doc.rect(boxX, boxY, boxW, boxH);
  doc.text(title, pageW / 2, boxY + boxH / 2 + 1.5, { align: "center" });
  if (mark) {
    doc.setFontSize(13);
    doc.text(mark, pageW - PDF_MARGIN, boxY + boxH / 2 + 1.5, { align: "right" });
  }
  return boxY + boxH + 4;
}

/** The gazette items table: Reference*, description, Quantity, Unit Price, Amount Excluding VAT (Rs.). */
export function drawItems(doc: jsPDF, startY: number, descriptionHeader: string, lines: TaxInvoiceLine[]) {
  const usableW = doc.internal.pageSize.getWidth() - PDF_MARGIN * 2;
  autoTable(doc, {
    startY,
    // A continuation page starts below the top margin, not under the title box.
    margin: { left: PDF_MARGIN, right: PDF_MARGIN, top: PDF_MARGIN, bottom: PDF_MARGIN + 6 },
    theme: "grid",
    styles: baseStyles,
    // The column headings must repeat on every continuation page.
    showHead: "everyPage",
    headStyles: { fillColor: [255, 255, 255], textColor: BLACK, fontStyle: "bold", lineColor: BLACK, lineWidth: 0.2 },
    head: [["Reference*", descriptionHeader, "Quantity", "Unit Price", "Amount Excluding VAT (Rs.)"]],
    body: [
      ...lines.map((l) => [
        l.reference,
        l.description,
        l.qty ? String(l.qty) : "",
        l.qty ? fmt(l.unitPrice, l.unitPriceDecimals) : "",
        fmt(l.amountExVat),
      ]),
      // Pad to at least 4 rows to mirror the specimen.
      ...Array.from({ length: Math.max(0, 4 - lines.length) }, () => ["", "", "", "", ""]),
    ],
    columnStyles: {
      0: { cellWidth: usableW * 0.12 },
      1: { cellWidth: usableW * 0.40 },
      2: { cellWidth: usableW * 0.11, halign: "right" },
      3: { cellWidth: usableW * 0.16, halign: "right" },
      4: { cellWidth: usableW * 0.21, halign: "right" },
    },
  });
  return nextY(doc);
}

/** Right-aligned label/value totals followed by full-width text rows. */
export function drawTotals(
  doc: jsPDF,
  startY: number,
  rows: { label: string; value: string }[],
  textRows: string[],
) {
  const usableW = doc.internal.pageSize.getWidth() - PDF_MARGIN * 2;
  autoTable(doc, {
    startY,
    margin: { left: PDF_MARGIN, right: PDF_MARGIN, top: PDF_MARGIN, bottom: PDF_MARGIN + 6 },
    theme: "grid",
    styles: baseStyles,
    body: [
      ...rows.map((r) => [
        { content: r.label, styles: { halign: "right" as const, fontStyle: "bold" as const } },
        { content: r.value, styles: { halign: "right" as const } },
      ]),
      ...textRows.map((t) => [{ content: t, colSpan: 2 }]),
    ],
    columnStyles: { 0: { cellWidth: usableW * 0.79 }, 1: { cellWidth: usableW * 0.21 } },
  });
}

/**
 * Every sheet has to identify the document it belongs to and its place in the
 * set, or a detached page is unattributable. A copy says so on every page.
 */
export function drawFooter(doc: jsPDF, ident: string, extra: string) {
  const pageW = doc.internal.pageSize.getWidth();
  const pageH = doc.internal.pageSize.getHeight();
  const pages = doc.getNumberOfPages();
  doc.setFont("helvetica", "normal");
  doc.setFontSize(7.5);
  doc.setTextColor(0, 0, 0);
  for (let p = 1; p <= pages; p++) {
    doc.setPage(p);
    doc.text(extra ? `${ident}  ·  ${extra}` : ident, PDF_MARGIN, pageH - 8);
    doc.text(`Page ${p} of ${pages}`, pageW - PDF_MARGIN, pageH - 8, { align: "right" });
  }
}

/**
 * VAT rows in gazette order. One rate: "VAT Amount (Total Value of Supply @ r%)".
 * Several: a row per rate and a total beneath, so every figure is attributable.
 */
export function vatRows(
  bands: VatBand[],
  vatAmount: number,
  singleLabel: (rate: string) => string,
  bandLabel: (base: string, rate: string) => string,
  totalLabel: string,
): { label: string; value: string }[] {
  if (bands.length === 1) {
    return [{ label: singleLabel(formatRate(bands[0].rate)), value: fmt(vatAmount) }];
  }
  return [
    ...bands.map((b) => ({ label: bandLabel(fmt(b.base), formatRate(b.rate)), value: fmt(b.vat) })),
    { label: totalLabel, value: fmt(vatAmount) },
  ];
}

/**
 * The totals block, in gazette order. The VAT row names the rate actually
 * charged; an invoice carrying more than one rate gets a row per rate and a
 * total beneath, so every figure on the document is attributable to a rate.
 */
export function totalsRows(model: TaxInvoiceModel): { label: string; value: string }[] {
  return [
    { label: "Total Value of Supply:", value: fmt(model.totalValueOfSupply) },
    ...vatRows(
      model.vatBands,
      model.vatAmount,
      (r) => `VAT Amount (Total Value of Supply @ ${r}):`,
      (b, r) => `VAT Amount (${b} @ ${r}):`,
      "Total VAT Amount:",
    ),
    { label: "Total Amount/consideration including VAT:", value: fmt(model.totalIncludingVat) },
  ];
}

/**
 * Build the statutory VAT Tax Invoice (IRD Gazette 2481/22, Annexure I) as a
 * vector PDF — real text + lines, selectable and crisp. A4 portrait, ~15mm
 * margins. The layout/labels/ordering are mandated by the gazette.
 */
export function buildTaxInvoicePdf(model: TaxInvoiceModel): jsPDF {
  const doc = new jsPDF({ orientation: "portrait", unit: "mm", format: "a4" });
  const usableW = doc.internal.pageSize.getWidth() - PDF_MARGIN * 2;
  const half = usableW / 2;

  const headerStartY = drawTitle(doc, "TAX INVOICE", copyMark(model.issue));

  const supplierBlock =
    `Date of Invoice: ${model.dateOfInvoice}\n\n` +
    `Supplier's TIN: ${model.supplier.tin}\n` +
    `Supplier's Name: ${model.supplier.name}\n` +
    `Address: ${model.supplier.address}\n` +
    `Telephone No.:* ${model.supplier.phone}`;

  const purchaserBlock =
    `Tax Invoice No.: ${model.invoiceNo}\n\n` +
    `Purchaser's TIN: ${model.purchaser.tin}\n` +
    `Purchaser's Name: ${model.purchaser.name}\n` +
    `Address: ${model.purchaser.address}\n` +
    `Telephone No.:* ${model.purchaser.phone}`;

  // ── Supplier / Purchaser header (bordered grid) ─────────────────────
  autoTable(doc, {
    startY: headerStartY,
    margin: { left: PDF_MARGIN, right: PDF_MARGIN },
    theme: "grid",
    styles: baseStyles,
    body: [
      [supplierBlock, purchaserBlock],
      [`Date of Supply: ${model.dateOfSupply}`, `Place of Supply:* ${model.placeOfSupply}`],
      [{ content: `Additional Information if any:* ${model.additionalInfo}`, colSpan: 2 }],
    ],
    columnStyles: { 0: { cellWidth: half }, 1: { cellWidth: half } },
  });

  const afterItems = drawItems(doc, nextY(doc), model.descriptionHeader, model.lines);
  drawTotals(doc, afterItems, totalsRows(model), [
    `Total Amount in words:* ${model.totalInWords}`,
    `Mode of Payment:* ${model.modeOfPayment}`,
  ]);
  drawFooter(
    doc,
    `Tax Invoice No.: ${model.invoiceNo}  ·  Supplier's TIN: ${model.supplier.tin}`,
    copyFooter(model.issue),
  );
  return doc;
}

/**
 * Issue (or re-issue as a copy) and save the tax invoice. Every check in
 * `loadTaxInvoice` runs before anything is recorded, so a refused invoice is
 * never marked issued.
 */
export async function downloadTaxInvoicePdf(invoiceId: string, tenantId: string): Promise<TaxInvoiceModel> {
  const loaded = await loadTaxInvoice(invoiceId, tenantId);
  const model = await issueTaxInvoice(loaded, invoiceId);
  const doc = buildTaxInvoicePdf(model);
  const safeNo = (model.invoiceNo || invoiceId).replace(/[^\w.-]+/g, "_");
  doc.save(`tax-invoice-${safeNo}${model.issue.kind === "copy" ? `-copy-${model.issue.copyNo}` : ""}.pdf`);
  return model;
}
