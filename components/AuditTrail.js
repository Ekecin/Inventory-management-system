"use client";

import { useCallback, useEffect, useMemo, useState } from "react";
import { RefreshCw, Search, X } from "lucide-react";
import { supabase } from "@/lib/supabase";
import { tracked } from "@/lib/tracker";

const ENTITY = { item: "Inventory", sale: "Sales", supplier: "Suppliers", purchase_order: "Purchase orders", team: "Team", settings: "Settings" };
const ACTION = {
  item: { created: "Added item", updated: "Edited item", deleted: "Deleted item" },
  sale: { recorded: "Recorded a sale" },
  supplier: { created: "Added supplier", updated: "Edited supplier", activated: "Reactivated supplier", deactivated: "Marked supplier inactive", archived: "Archived supplier", restored: "Restored supplier" },
  purchase_order: { created: "Created purchase order", approved: "Approved purchase order", rejected: "Rejected purchase order", status_changed: "Changed order status", updated: "Edited purchase request" },
  team: { added: "Added team member", invited: "Invited team member", role_changed: "Changed a role", permissions_changed: "Changed permissions", removed: "Removed team member" },
  settings: { limit_changed: "Changed the purchase approval limit" }
};
const FIELD = {
  name: "Name", sku: "SKU", category: "Category", quantity: "Quantity", unit_price: "Price", reorder_level: "Reorder level", supplier: "Supplier",
  total: "Total", discount: "Discount", status: "Status", role: "Role", permissions: "Permissions", limit: "Limit", edited_by_owner: "Edited by owner",
  contact_person: "Contact person", phone: "Phone", alt_phone: "Alternative phone", email: "Email", address: "Address", city: "City", state: "State",
  country: "Country", website: "Website", notes: "Notes", archived_at: "Archived", bank_name: "Bank name", bank_account_name: "Bank account name", bank_account_number: "Bank account number"
};
const MONEY_KEYS = new Set(["unit_price", "total", "discount", "limit"]);
const money = (value) => new Intl.NumberFormat("en-NG", { style: "currency", currency: "NGN", maximumFractionDigits: 2 }).format(Number(value || 0));
const when = (value) => new Date(value).toLocaleString("en-NG", { dateStyle: "medium", timeStyle: "short" });

function show(key, value) {
  if (value === null || value === undefined || value === "") return "empty";
  if (Array.isArray(value)) return value.length ? value.join(", ") : "none";
  if (MONEY_KEYS.has(key) && !Number.isNaN(Number(value))) return money(value);
  return String(value);
}

function describe(details) {
  return Object.entries(details || {}).flatMap(([key, value]) => {
    const label = FIELD[key] || key;
    if (value && typeof value === "object" && !Array.isArray(value)) {
      if (value.changed) return [`${label} changed`];
      if ("from" in value) return [`${label}: ${show(key, value.from)} → ${show(key, value.to)}`];
    }
    if (key === "edited_by_owner") return value ? ["Edited by owner"] : [];
    return [`${label}: ${show(key, value)}`];
  });
}

export default function AuditTrail({ workspace }) {
  const [rows, setRows] = useState([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState("");
  const [query, setQuery] = useState("");
  const [type, setType] = useState("all");
  const [person, setPerson] = useState("all");

  const load = useCallback(async () => {
    if (!supabase) return;
    setLoading(true);
    const { data, error: loadError } = await tracked("audit.select", "GET", () => supabase.from("audit_log").select("*")
      .eq("business_id", workspace.business_id).order("created_at", { ascending: false }).limit(500));
    if (loadError) setError(/schema cache|does not exist/i.test(loadError.message) ? "Setup is incomplete. Run supabase/roles-approvals.sql in the Supabase SQL Editor." : loadError.message);
    else { setError(""); setRows(data || []); }
    setLoading(false);
  }, [workspace.business_id]);

  useEffect(() => { load(); }, [load]);

  const people = useMemo(() => Array.from(new Set(rows.map((r) => r.actor_email).filter(Boolean))).sort(), [rows]);
  const shown = useMemo(() => {
    const q = query.trim().toLowerCase();
    return rows.filter((r) => (type === "all" || r.entity_type === type) && (person === "all" || r.actor_email === person)
      && (!q || `${r.entity_name} ${r.actor_email} ${ACTION[r.entity_type]?.[r.action] || r.action}`.toLowerCase().includes(q)));
  }, [rows, query, type, person]);

  return (
    <>
      {error && <div className="alert error global-alert"><span>{error}</span><button onClick={() => setError("")}><X size={16} /></button></div>}
      <section className="panel inventory-panel">
        <div className="panel-heading inventory-heading">
          <div><h2>Audit trail</h2><p className="muted">{shown.length} of {rows.length} recent actions. Records can't be edited or deleted.</p></div>
          <div className="filters">
            <label className="search-box"><Search size={17} /><input value={query} onChange={(e) => setQuery(e.target.value)} placeholder="Search person or item…" /></label>
            <label className="select-box"><select value={type} onChange={(e) => setType(e.target.value)}><option value="all">All activity</option>{Object.entries(ENTITY).map(([k, v]) => <option key={k} value={k}>{v}</option>)}</select></label>
            <label className="select-box"><select value={person} onChange={(e) => setPerson(e.target.value)}><option value="all">Everyone</option>{people.map((p) => <option key={p} value={p}>{p}</option>)}</select></label>
            <button className="secondary" onClick={load}><RefreshCw size={16} /> Refresh</button>
          </div>
        </div>
        <div className="table-wrap"><table><thead><tr><th>WHEN</th><th>WHO</th><th>ACTION</th><th>WHAT</th><th>DETAILS</th></tr></thead><tbody>
          {loading ? <tr><td colSpan="5"><div className="empty-state"><p>Loading audit trail…</p></div></td></tr>
            : shown.length === 0 ? <tr><td colSpan="5"><div className="empty-state"><strong>No activity found</strong><p>Actions by your team will appear here.</p></div></td></tr>
            : shown.map((r) => (
              <tr key={r.id}>
                <td>{when(r.created_at)}</td>
                <td><strong>{r.actor_email || "System"}</strong>{r.actor_role && <small className="table-sub">{r.actor_role}</small>}</td>
                <td>{ACTION[r.entity_type]?.[r.action] || r.action}</td>
                <td>{r.entity_name || "—"}<small className="table-sub">{ENTITY[r.entity_type] || r.entity_type}</small></td>
                <td>{describe(r.details).map((line, i) => <div className="audit-line" key={i}>{line}</div>)}</td>
              </tr>))}
        </tbody></table></div>
      </section>
    </>
  );
}
