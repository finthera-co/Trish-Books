import { describe, it, expect, vi, beforeEach } from "vitest";

// loadSupplier reads tenants + tenant_tax_profiles; everything else here is pure.
const tables: Record<string, any> = {};
vi.mock("@/integrations/supabase/client", () => {
  const chain = (table: string) => {
    const c: any = {
      select: () => c,
      eq: () => c,
      maybeSingle: async () => ({ data: tables[table] ?? null, error: null }),
    };
    return c;
  };
  return { supabase: { from: (t: string) => chain(t), rpc: vi.fn() } };
});

import {
  isValidTin,
  gazetteSerialError,
  supplyLinesError,
  lineTreatments,
  purchaserParty,
  loadSupplier,
  computeTaxInvoiceFigures,
  TaxInvoiceError,
  type TaxInvoiceIssue,
  type TaxInvoiceModel,
} from "@/lib/taxInvoiceData";
import { copyMark, copyFooter, buildTaxInvoicePdf } from "@/lib/taxInvoicePdf";
import { vatRemainingByRate } from "@/lib/vatCreditNote";

describe("TIN (Gazette 2481/22 §2.1(a), §3.1(a))", () => {
  it("accepts exactly nine digits, trimmed", () => {
    expect(isValidTin("123456789")).toBe(true);
    expect(isValidTin(" 123456789 ")).toBe(true);
  });
  it("rejects anything else", () => {
    for (const t of ["", "12345678", "1234567890", "123-456-789", "12345678A", null, undefined]) {
      expect(isValidTin(t as any)).toBe(false);
    }
  });

  it("refuses a blank purchaser TIN and an 8-digit one, and names the fix", () => {
    expect(() => purchaserParty({ name: "Acme", tin: "" })).toThrow(TaxInvoiceError);
    expect(() => purchaserParty({ name: "Acme", tin: "" })).toThrow(/Acme has no TIN/);
    expect(() => purchaserParty({ name: "Acme", tin: "12345678" })).toThrow(/not a 9-digit TIN/);
  });
  it("returns the purchaser particulars when the TIN is valid", () => {
    expect(purchaserParty({ name: "Acme", tin: "987654321", address: "Colombo", mobile: "077" })).toEqual({
      tin: "987654321", name: "Acme", address: "Colombo", phone: "077",
    });
  });
});

describe("supplier gate", () => {
  beforeEach(() => {
    tables.tenants = { company_name: "Finco", tax_id: null, address: "Kandy", phone: "011" };
    tables.tenant_tax_profiles = { is_vat_registered: true, vat_registered_from: "2026-01-01", tin: "111222333" };
  });
  it("passes a registered supplier with a 9-digit TIN", async () => {
    await expect(loadSupplier("t", "2026-11-01")).resolves.toMatchObject({ tin: "111222333", name: "Finco" });
  });
  it("refuses a malformed supplier TIN", async () => {
    tables.tenant_tax_profiles.tin = "111-222-333";
    await expect(loadSupplier("t", "2026-11-01")).rejects.toThrow(/not a 9-digit TIN/);
  });
  it("refuses a supply dated before registration", async () => {
    await expect(loadSupplier("t", "2025-12-31")).rejects.toThrow(/before your VAT registration/);
  });
  it("refuses an unregistered supplier", async () => {
    tables.tenant_tax_profiles.is_vat_registered = false;
    await expect(loadSupplier("t", "2026-11-01")).rejects.toThrow(/not marked VAT registered/);
  });
});

describe("invoice serial (§4.1(a))", () => {
  it("accepts the gazette format stamped with the issue month", () => {
    expect(gazetteSerialError("26NOV_MAIN_00009", "2026-11-05")).toBeNull();
    expect(gazetteSerialError("26DEC_BR03_1", "2026-12-31")).toBeNull();
    expect(gazetteSerialError("26OCT_A1B2C3D4E5F6G7H_1", "2026-10-01")).toBeNull(); // 15-char QQQQ
  });
  it("rejects spaces, hyphens, lowercase months and letters in the sequence", () => {
    for (const s of ["26NOV MAIN 1", "26NOV-MAIN-1", "26Nov_MAIN_1", "26NOV_MAIN_1A", "26NOV__1", "INV-0001"]) {
      expect(gazetteSerialError(s, "2026-11-05")).toMatch(/not in the gazette format/);
    }
  });
  it("rejects a QQQQ longer than 15 characters", () => {
    expect(gazetteSerialError("26NOV_ABCDEFGHIJKLMNOP_1", "2026-11-05")).toMatch(/not in the gazette format/);
  });
  it("rejects a number over 40 characters", () => {
    const s = "26NOV_ABCDEFGHIJKLMNO_" + "1".repeat(19); // 41 chars
    expect(s.length).toBe(41);
    expect(gazetteSerialError(s, "2026-11-05")).toMatch(/longer than the 40 characters/);
  });
  it("rejects a YYMMM that does not match the issue date", () => {
    expect(gazetteSerialError("26NOV_MAIN_1", "2026-12-01")).toMatch(/expected 26DEC/);
    expect(gazetteSerialError("25NOV_MAIN_1", "2026-11-01")).toMatch(/expected 26NOV/);
  });
  it("does not hold invoices issued before 1 Oct 2026 to the format", () => {
    expect(gazetteSerialError("INV-0001", "2026-09-30")).toBeNull();
  });
});

describe("supplies subject to VAT only (§4.2)", () => {
  const std = { tax_type: "VAT", vat_treatment: "standard" };
  const zr = { tax_type: "VAT", vat_treatment: "zero_rated" };
  const ex = { tax_type: "VAT", vat_treatment: "exempt" };
  const sscl = { tax_type: "SSCL", vat_treatment: null };

  it("collects treatments from the line's code, its group and its ledger rows — VAT only", () => {
    expect(lineTreatments({ tax_codes: std })).toEqual(["standard"]);
    expect(lineTreatments({ tax_groups: { tax_group_members: [{ tax_codes: sscl }, { tax_codes: std }] } })).toEqual(["standard"]);
    expect(lineTreatments({}, [{ tax_codes: zr }])).toEqual(["zero_rated"]);
    expect(lineTreatments({ tax_codes: sscl })).toEqual([]);
  });

  it("allows standard and zero-rated lines", () => {
    expect(supplyLinesError([
      { label: "Widget", treatments: ["standard"], legacyTaxed: false },
      { label: "Export", treatments: ["zero_rated"], legacyTaxed: false },
    ])).toBeNull();
  });
  it("refuses an exempt line and names it", () => {
    expect(supplyLinesError([
      { label: "Widget", treatments: ["standard"], legacyTaxed: false },
      { label: "Rice", treatments: ["exempt"], legacyTaxed: false },
    ])).toMatch(/Exempt line\(s\): "Rice"/);
  });
  it("refuses a line with no VAT code at all", () => {
    expect(supplyLinesError([{ label: "Freight", treatments: [], legacyTaxed: false }])).toMatch(/no VAT code: "Freight"/);
  });
  it("accepts a legacy-taxed line", () => {
    expect(supplyLinesError([{ label: "Old", treatments: [], legacyTaxed: true }])).toBeNull();
  });
});

describe("copy marking", () => {
  const issue = (kind: TaxInvoiceIssue["kind"], copyNo = 0): TaxInvoiceIssue =>
    ({ kind, copyNo, issuedAt: kind === "preview" ? null : "2026-12-07T10:00:00Z" });

  it("marks only copies, on the title and every footer", () => {
    expect(copyMark(issue("original"))).toBeNull();
    expect(copyFooter(issue("original"))).toBe("");
    expect(copyMark(issue("copy", 2))).toBe("COPY");
    expect(copyFooter(issue("copy", 2))).toBe("Copy 2 — original issued 12/07/2026");
  });

  it("prints COPY in the PDF of a second issue and not in the original", () => {
    const base: TaxInvoiceModel = {
      supplier: { tin: "111222333", name: "Finco", address: "Kandy", phone: "" },
      purchaser: { tin: "987654321", name: "Acme", address: "Colombo", phone: "" },
      invoiceNo: "26DEC_MAIN_1", dateOfInvoice: "12/07/2026", dateOfSupply: "12/07/2026",
      placeOfSupply: "", additionalInfo: "", modeOfPayment: "Cash", descriptionHeader: "Description of Services",
      lines: [{ reference: "", description: "Audit", nature: "Service", qty: 1, unitPrice: 1000, unitPriceDecimals: 2, amountExVat: 1000 }],
      totalValueOfSupply: 1000, vatBands: [{ rate: 18, base: 1000, vat: 180 }], vatAmount: 180,
      totalIncludingVat: 1180, totalInWords: "One Thousand One Hundred and Eighty Rupees Only", currency: "LKR",
      apportioned: false, issue: issue("original"),
    };
    const text = (m: TaxInvoiceModel) => buildTaxInvoicePdf(m).output();
    expect(text(base)).not.toContain("(COPY)");
    const copy = text({ ...base, issue: issue("copy", 1) });
    expect(copy).toContain("(COPY)");
    expect(copy).toContain("Copy 1");
  });
});

describe("VAT credit note figures", () => {
  it("reconcile from the credit note's negative ledger rows once flipped positive", () => {
    const rows = [{ source_line_id: "C1", base_amount: -1000, tax_amount: -180, rate_applied: 18, tax_codes: { tax_type: "VAT", collection_mode: "output" } }];
    const positive = rows.map((t) => ({ ...t, base_amount: -t.base_amount, tax_amount: -t.tax_amount }));
    const { lines, apportioned } = computeTaxInvoiceFigures({
      items: [{ id: "C1", quantity: 1, unit_price: 1000, tax_id: null }],
      txns: positive,
      subtotal: 1000, taxAmount: 180, totalAmount: 1180,
    });
    expect(apportioned).toBe(false);
    expect(lines).toEqual([{ amountExVat: 1000, vat: 180, rate: 18 }]);
  });

  it("finds a rate the credit notes over-reverse", () => {
    const v = (amt: number, rate = 18) => ({ tax_amount: amt, rate_applied: rate, tax_codes: { tax_type: "VAT" } });
    const ok = vatRemainingByRate([v(180), v(0, 0)], [v(-100), v(-80)]);
    expect([...ok.values()].every((x) => x >= 0)).toBe(true);
    const over = vatRemainingByRate([v(180)], [v(-100), v(-100)]);
    expect(over.get("18.0000")).toBe(-20);
    // SSCL rows don't count toward VAT.
    expect(vatRemainingByRate([{ tax_amount: 50, rate_applied: 2.5, tax_codes: { tax_type: "SSCL" } }], []).size).toBe(0);
  });
});
