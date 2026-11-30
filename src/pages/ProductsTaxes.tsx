import { Plus, ArrowRight, Lock, Pencil } from "lucide-react";
import { Link, useNavigate } from "react-router-dom";
import { Button } from "@/components/ui/button";
import { useState } from "react";
import { useProducts, useCreateProduct, useUpdateProduct, useTaxes, useAccounts } from "@/hooks/useData";
import { useTaxGroups, useTaxCodes } from "@/hooks/useTaxEngine";
import AccountSelector from "@/components/shared/AccountSelector";
import { Dialog, DialogContent, DialogHeader, DialogTitle } from "@/components/ui/dialog";
import { Tabs, TabsContent, TabsList, TabsTrigger } from "@/components/ui/tabs";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { Alert, AlertDescription } from "@/components/ui/alert";

// A product's default tax is now either a group or a single code. We encode
// the Select value as "g:<id>" / "c:<id>" / "" so one control covers both.
type DefaultTaxValue = string;

export default function ProductsTaxes() {
  const navigate = useNavigate();
  // Product form
  const [productOpen, setProductOpen] = useState(false);
  // null = creating a new product; otherwise the id of the product being edited
  const [editingId, setEditingId] = useState<string | null>(null);
  const [productName, setProductName] = useState("");
  const [productSku, setProductSku] = useState("");
  const [productDesc, setProductDesc] = useState("");
  const [productPrice, setProductPrice] = useState(0);
  const [defaultTax, setDefaultTax] = useState<DefaultTaxValue>("");
  const [productAccountId, setProductAccountId] = useState("");
  const [productExpenseAccountId, setProductExpenseAccountId] = useState("");
  const [productType, setProductType] = useState<"service" | "non_inventory">("service");

  const { data: products, isLoading: productsLoading } = useProducts();
  const { data: taxes, isLoading: taxesLoading } = useTaxes();
  const { data: taxGroups } = useTaxGroups();
  const { data: taxCodes } = useTaxCodes();
  const { data: accounts } = useAccounts();
  const createProduct = useCreateProduct();
  const updateProduct = useUpdateProduct();
  const isSaving = createProduct.isPending || updateProduct.isPending;

  const revenueAccounts = accounts?.filter((a) => a.is_postable !== false && (a.account_type === "Income" || a.account_type === "Other Income" || a.account_type === "Revenue")) || [];
  const activeGroups = (taxGroups || []).filter((g) => g.is_active);
  const activeCodes = (taxCodes || []).filter((c) => c.is_active);

  const resetForm = () => {
    setEditingId(null);
    setProductName("");
    setProductSku("");
    setProductDesc("");
    setProductPrice(0);
    setDefaultTax("");
    setProductAccountId("");
    setProductType("service");
    setProductExpenseAccountId("");
  };

  const openCreate = () => {
    resetForm();
    setProductOpen(true);
  };

  const openEdit = (p: any) => {
    setEditingId(p.id);
    setProductName(p.name ?? "");
    setProductSku(p.sku ?? "");
    setProductDesc(p.description ?? "");
    setProductPrice(Number(p.price) || 0);
    setDefaultTax(p.default_tax_group_id ? `g:${p.default_tax_group_id}` : p.default_tax_code_id ? `c:${p.default_tax_code_id}` : "");
    setProductAccountId(p.income_account_id ?? "");
    setProductType(p.type === "non_inventory" ? "non_inventory" : "service");
    setProductExpenseAccountId(p.expense_account_id ?? "");
    setProductOpen(true);
  };

  const handleSaveProduct = async () => {
    const default_tax_group_id = defaultTax.startsWith("g:") ? defaultTax.slice(2) : null;
    const default_tax_code_id = defaultTax.startsWith("c:") ? defaultTax.slice(2) : null;

    if (editingId) {
      await updateProduct.mutateAsync({
        id: editingId,
        name: productName,
        sku: productSku || null,
        description: productDesc || null,
        price: productPrice,
        default_tax_group_id,
        default_tax_code_id,
        income_account_id: productAccountId || null,
        type: productType,
        expense_account_id: productType === "non_inventory" ? (productExpenseAccountId || null) : null,
      });
      setProductOpen(false);
      resetForm();
      return;
    }

    await createProduct.mutateAsync({
      name: productName,
      sku: productSku || undefined,
      description: productDesc || undefined,
      price: productPrice,
      default_tax_group_id,
      default_tax_code_id,
      income_account_id: productAccountId || undefined,
      type: productType,
      expense_account_id: productExpenseAccountId || undefined,
    });
    setProductOpen(false);
    resetForm();
  };

  return (
    <div className="space-y-6">
      <div className="page-header">
        <div>
          <h1 className="page-title">Products &amp; Taxes</h1>
          <p className="page-description">Manage products/services. Tax codes have moved to Tax Configuration.</p>
        </div>
      </div>

      <Tabs defaultValue="products">
        <TabsList>
          <TabsTrigger value="products">Products</TabsTrigger>
          <TabsTrigger value="taxes">Tax Rates (legacy)</TabsTrigger>
        </TabsList>

        <TabsContent value="products" className="space-y-4 mt-4">
          <div className="flex justify-end">
            <Button onClick={openCreate}><Plus className="w-4 h-4" />Add Product</Button>
            <Dialog open={productOpen} onOpenChange={(open) => { setProductOpen(open); if (!open) resetForm(); }}>
              <DialogContent>
                <DialogHeader><DialogTitle>{editingId ? "Edit Product/Service" : "Create Product/Service"}</DialogTitle></DialogHeader>
                <div className="space-y-4 pt-4">
                  <div className="grid grid-cols-2 gap-4">
                    <div>
                      <label className="text-sm font-medium">Name</label>
                      <input type="text" value={productName} onChange={(e) => setProductName(e.target.value)}
                        className="mt-1 w-full text-sm border rounded-md px-3 py-2 bg-background text-foreground" placeholder="Consulting Service" />
                    </div>
                    <div>
                      <label className="text-sm font-medium">SKU / Code</label>
                      <input type="text" value={productSku} onChange={(e) => setProductSku(e.target.value)}
                        className="mt-1 w-full text-sm border rounded-md px-3 py-2 bg-background text-foreground" placeholder="Optional" />
                    </div>
                  </div>
                  <div>
                    <label className="text-sm font-medium">Description</label>
                    <input type="text" value={productDesc} onChange={(e) => setProductDesc(e.target.value)}
                      className="mt-1 w-full text-sm border rounded-md px-3 py-2 bg-background text-foreground" />
                  </div>
                  <div className="grid grid-cols-2 gap-4">
                    <div>
                      <label className="text-sm font-medium">Price</label>
                      <input type="number" value={productPrice || ""} onChange={(e) => setProductPrice(Number(e.target.value))}
                        className="mt-1 w-full text-sm border rounded-md px-3 py-2 bg-background text-foreground" />
                    </div>
                    <div>
                      <label className="text-sm font-medium">Default sales tax (output VAT)</label>
                      {/* groups first, then codes (grouped sections) */}
                      <select value={defaultTax} onChange={(e) => setDefaultTax(e.target.value)}
                        className="mt-1 w-full text-sm border rounded-md px-3 py-2 bg-background text-foreground">
                        <option value="">No tax</option>
                        {activeGroups.length > 0 && (
                          <optgroup label="Tax Groups">
                            {activeGroups.map((g) => <option key={g.id} value={`g:${g.id}`}>{g.code} — {g.name}</option>)}
                          </optgroup>
                        )}
                        {activeCodes.length > 0 && (
                          <optgroup label="Tax Codes">
                            {activeCodes.map((c) => <option key={c.id} value={`c:${c.id}`}>{c.code} — {c.name}</option>)}
                          </optgroup>
                        )}
                      </select>
                    </div>
                  </div>
                  <div>
                    <label className="text-sm font-medium">Income Account</label>
                    <select value={productAccountId} onChange={(e) => setProductAccountId(e.target.value)}
                      className="mt-1 w-full text-sm border rounded-md px-3 py-2 bg-background text-foreground">
                      <option value="">Select account...</option>
                      {revenueAccounts.map((a) => <option key={a.id} value={a.id}>{a.account_code} - {a.account_name}</option>)}
                    </select>
                  </div>
                  <div>
                    <label className="text-sm font-medium">Product Type</label>
                    <select value={productType} onChange={(e) => setProductType(e.target.value as "service" | "non_inventory")}
                      className="mt-1 w-full text-sm border rounded-md px-3 py-2 bg-background text-foreground">
                      <option value="service">Service</option>
                      <option value="non_inventory">Non-Inventory</option>
                    </select>
                  </div>
                  {productType === "non_inventory" && (
                    <div>
                      <label className="text-sm font-medium">COGS / Expense Account</label>
                      <p className="text-xs text-muted-foreground mt-0.5 mb-1">Debited when this product is sold</p>
                      <AccountSelector value={productExpenseAccountId} onChange={(id) => setProductExpenseAccountId(id)}
                        types={["Cost of Goods Sold", "Expense"]} placeholder="Search account…" />
                    </div>
                  )}
                  <Button onClick={handleSaveProduct} disabled={!productName || isSaving} className="w-full">
                    {editingId
                      ? (updateProduct.isPending ? "Saving..." : "Save Changes")
                      : (createProduct.isPending ? "Creating..." : "Create Product")}
                  </Button>
                </div>
              </DialogContent>
            </Dialog>
          </div>

          <div className="stat-card">
            {productsLoading ? (
              <p className="text-center py-8 text-muted-foreground">Loading...</p>
            ) : !products?.length ? (
              <p className="text-center py-8 text-muted-foreground">No products found. Create your first product.</p>
            ) : (
              <table className="data-table">
                <thead><tr><th>Name</th><th>SKU</th><th>Description</th><th>Default Tax</th><th className="text-right">Price</th><th className="w-12"></th></tr></thead>
                <tbody>
                  {products.map((p) => (
                    <tr key={p.id} className="cursor-pointer hover:bg-muted/40" onClick={() => navigate(`/sales/products/${p.id}`)}>
                      <td className="font-medium text-foreground">{p.name}</td>
                      <td className="text-muted-foreground">{(p as any).sku || "-"}</td>
                      <td className="text-muted-foreground">{p.description || "-"}</td>
                      <td>
                        <span className="inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium bg-secondary text-secondary-foreground">
                          {(() => {
                            const gid = (p as any).default_tax_group_id;
                            const cid = (p as any).default_tax_code_id;
                            if (gid) return activeGroups.find((g) => g.id === gid)?.code ?? "Group";
                            if (cid) return activeCodes.find((c) => c.id === cid)?.code ?? "Code";
                            if ((p.taxes as any)?.tax_name) return `${(p.taxes as any).tax_name} (legacy)`;
                            return "No tax";
                          })()}
                        </span>
                      </td>
                      <td className="text-right font-medium text-foreground">LKR {Number(p.price).toLocaleString()}</td>
                      <td className="text-right">
                        <Button variant="ghost" size="icon" className="h-8 w-8" title="Edit product"
                          onClick={(e) => { e.stopPropagation(); openEdit(p); }}>
                          <Pencil className="w-4 h-4" />
                        </Button>
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            )}
          </div>
        </TabsContent>

        <TabsContent value="taxes" className="space-y-4 mt-4">
          <Alert>
            <ArrowRight className="h-4 w-4" />
            <AlertDescription>
              Tax codes have moved to{" "}
              <Link to="/settings/tax" className="font-medium underline">Tax Configuration</Link>. The list below is the
              legacy tax-rate table, kept read-only for reference — new sales and purchases use effective-dated tax codes
              and groups.
            </AlertDescription>
          </Alert>

          <Card>
            <CardHeader>
              <CardTitle className="text-base flex items-center gap-2">
                <Lock className="w-4 h-4 text-muted-foreground" /> Legacy tax rates (read-only)
              </CardTitle>
            </CardHeader>
            <CardContent>
              {taxesLoading ? (
                <p className="text-center py-8 text-muted-foreground">Loading...</p>
              ) : !taxes?.length ? (
                <p className="text-center py-8 text-muted-foreground">No legacy tax rates.</p>
              ) : (
                <table className="data-table w-full">
                  <thead><tr><th>Tax Name</th><th className="text-right">Rate</th></tr></thead>
                  <tbody>
                    {taxes.map((t) => (
                      <tr key={t.id}>
                        <td className="font-medium text-foreground">{t.tax_name}</td>
                        <td className="text-right font-medium text-foreground">{Number(t.tax_rate)}%</td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              )}
            </CardContent>
          </Card>
        </TabsContent>
      </Tabs>
    </div>
  );
}
