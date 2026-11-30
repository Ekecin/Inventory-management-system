"use client";

import { useCallback, useEffect, useMemo, useState } from "react";
import { Archive, Check, ChevronDown, CirclePlus, Edit3, FileText, History, Mail, Phone, RotateCcw, Search, Truck, X } from "lucide-react";
import { supabase } from "@/lib/supabase";
import { tracked } from "@/lib/tracker";

const emptySupplier = {
  name: "", contact_person: "", phone: "", alt_phone: "", email: "", address: "",
  city: "", state: "", country: "", website: "", notes: "", status: "active",
  bank_name: "", bank_account_name: "", bank_account_number: ""
};

const FIELD_LABELS = {
  name: "Company name", contact_person: "Contact person", phone: "Phone", alt_phone: "Alternative phone",
  email: "Email", address: "Address", city: "City", state: "State", country: "Country",
  website: "Website", notes: "Notes", status: "Status", archived_at: "Archived",
  bank_name: "Bank name", bank_account_name: "Bank account name", bank_account_number: "Bank account number"
};

const ACTION_LABELS = {
  created: "Created", updated: "Updated", activated: "Reactivated",
  deactivated: "Marked inactive", archived: "Archived", restored: "Restored from archive"
};

const when = (value) => new Date(value).toLocaleString("en-NG", { dateStyle: "medium", timeStyle: "short" });
const digits = (value) => String(value || "").replace(/\D/g, "");
const webHref = (url) => (/^https?:\/\//i.test(url) ? url : `https://${url}`);

function friendlyError(error) {
  if (error?.code === "23505") return "A supplier with this name already exists.";
  if (error?.code === "42501" || /row-level security/i.test(error?.message || "")) return "Only managers can manage suppliers.";
  if (error?.code === "42P01" || /schema cache/i.test(error?.message || "")) return "Supplier tables are missing. Run supabase/suppliers.sql in the Supabase SQL Editor.";
  return error?.message || "Something went wrong.";
}

function SupplierStatus({ supplier }) {
  if (supplier.archived_at) return <span className="status neutral"><span /> Archived</span>;
  return supplier.status === "active"
    ? <span className="status healthy"><span /> Active</span>
    : <span className="status neutral"><span /> Inactive</span>;
}

export default function SupplierManagement({ workspace, onCreatePurchaseOrder }) {
  const [suppliers, setSuppliers] = useState([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState("");
  const [notice, setNotice] = useState("");
  const [query, setQuery] = useState("");
  const [filter, setFilter] = useState("current");
  const [view, setView] = useState("directory");
  const [selected, setSelected] = useState(null);
  const [history, setHistory] = useState([]);
  const [auditLog, setAuditLog] = useState([]);
  const [formOpen, setFormOpen] = useState(false);
  const [editing, setEditing] = useState(null);
  const [form, setForm] = useState(emptySupplier);
  const [saving, setSaving] = useState(false);
  const [formError, setFormError] = useState("");
  const [showBank, setShowBank] = useState(false);

  const load = useCallback(async () => {
    if (!supabase) return;
    setLoading(true);
    const { data, error: loadError } = await tracked("suppliers.select", "GET", () => supabase
      .from("suppliers").select("*").eq("business_id", workspace.business_id).order("name"));
    if (loadError) setError(friendlyError(loadError)); else { setError(""); setSuppliers(data || []); }
    setLoading(false);
  }, [workspace.business_id]);

  useEffect(() => { load(); }, [load]);

  const loadAudit = useCallback(async (supplierId) => {
    let request = supabase.from("audit_log").select("*").eq("business_id", workspace.business_id).eq("entity_type", "supplier")
      .order("created_at", { ascending: false }).limit(supplierId ? 50 : 200);
    if (supplierId) request = request.eq("entity_id", supplierId);
    const { data, error: auditError } = await tracked("suppliers.audit", "GET", () => request);
    if (auditError) { setError(friendlyError(auditError)); return []; }
    return data || [];
  }, [workspace.business_id]);

  useEffect(() => {
    if (view === "audit") loadAudit().then(setAuditLog);
  }, [view, loadAudit]);

  useEffect(() => {
    if (!selected) { setHistory([]); return; }
    loadAudit(selected.id).then(setHistory);
  }, [selected?.id, suppliers, loadAudit]);

  const shown = useMemo(() => {
    const q = query.trim().toLowerCase();
    const qDigits = digits(query);
    return suppliers.filter((s) => {
      const archived = Boolean(s.archived_at);
      const matchesFilter = filter === "all" ? true
        : filter === "archived" ? archived
        : archived ? false
        : filter === "current" ? true : s.status === filter;
      if (!matchesFilter) return false;
      if (!q) return true;
      return s.name.toLowerCase().includes(q)
        || s.contact_person.toLowerCase().includes(q)
        || s.phone.toLowerCase().includes(q) || s.alt_phone.toLowerCase().includes(q)
        || (qDigits.length >= 3 && (digits(s.phone).includes(qDigits) || digits(s.alt_phone).includes(qDigits)));
    });
  }, [suppliers, query, filter]);

  const current = selected ? suppliers.find((s) => s.id === selected.id) || null : null;

  function openAdd() { setEditing(null); setForm(emptySupplier); setFormError(""); setFormOpen(true); }
  function openEdit(supplier) {
    setEditing(supplier);
    setForm({ ...emptySupplier, ...Object.fromEntries(Object.keys(emptySupplier).map((k) => [k, supplier[k] ?? ""])) });
    setFormError(""); setFormOpen(true);
  }
  function change(event) { setForm((f) => ({ ...f, [event.target.name]: event.target.value })); }

  async function save(event) {
    event.preventDefault();
    if (!form.name.trim()) return setFormError("Supplier or company name is required.");
    if (!form.phone.trim()) return setFormError("Phone number is required.");
    if (form.email.trim() && !/^\S+@\S+\.\S+$/.test(form.email.trim())) return setFormError("Enter a valid email address or leave it empty.");
    setSaving(true); setFormError("");
    const payload = Object.fromEntries(Object.keys(emptySupplier).map((k) => [k, String(form[k] ?? "").trim()]));
    const { data, error: saveError } = editing
      ? await tracked("suppliers.update", "PATCH", () => supabase.from("suppliers").update(payload).eq("id", editing.id).select().single())
      : await tracked("suppliers.insert", "POST", () => supabase.from("suppliers").insert({ ...payload, business_id: workspace.business_id }).select().single());
    setSaving(false);
    if (saveError) return setFormError(friendlyError(saveError));
    setFormOpen(false);
    setNotice(editing ? "Supplier updated." : "Supplier added.");
    await load();
    if (editing && selected) setSelected(data);
  }

  async function patch(supplier, changes, message) {
    setError("");
    const { error: patchError } = await tracked("suppliers.update", "PATCH", () => supabase.from("suppliers").update(changes).eq("id", supplier.id));
    if (patchError) return setError(friendlyError(patchError));
    setNotice(message);
    await load();
  }

  const setStatus = (s, status) => patch(s, { status }, status === "active" ? "Supplier reactivated." : "Supplier marked inactive.");
  const archive = (s) => window.confirm(`Archive ${s.name}? It will be hidden from the directory and can't be used for new purchase orders. You can restore it later.`)
    && patch(s, { archived_at: new Date().toISOString() }, "Supplier archived.");
  const restore = (s) => patch(s, { archived_at: null }, "Supplier restored as inactive. Reactivate it to use it again.");

  return (
    <>
      {error && <div className="alert error global-alert"><span>{error}</span><button onClick={() => setError("")}><X size={16} /></button></div>}
      {notice && <div className="alert success global-alert"><Check size={16} /> {notice}<button onClick={() => setNotice("")}><X size={16} /></button></div>}

      <section className="panel inventory-panel">
        <div className="panel-heading inventory-heading">
          <div>
            <h2>{view === "audit" ? "Supplier audit history" : "Supplier directory"}</h2>
            <p className="muted">{view === "audit" ? `${auditLog.length} recent actions` : `${shown.length} ${shown.length === 1 ? "supplier" : "suppliers"} shown`}</p>
          </div>
          <div className="filters">
            {view === "directory" && <>
              <label className="search-box"><Search size={17} /><input value={query} onChange={(e) => setQuery(e.target.value)} placeholder="Search company, contact or phone…" /></label>
              <label className="select-box"><select value={filter} onChange={(e) => setFilter(e.target.value)}>
                <option value="current">All suppliers</option><option value="active">Active</option><option value="inactive">Inactive</option><option value="archived">Archived</option>
              </select><ChevronDown size={15} /></label>
            </>}
            <button className="secondary" onClick={() => setView(view === "audit" ? "directory" : "audit")}>
              {view === "audit" ? <><Truck size={16} /> Directory</> : <><History size={16} /> Audit history</>}
            </button>
            <button className="primary" onClick={openAdd}><CirclePlus size={17} /> Add supplier</button>
          </div>
        </div>

        {view === "directory" ? (
          <div className="table-wrap"><table><thead><tr><th>SUPPLIER</th><th>CONTACT PERSON</th><th>PHONE</th><th>EMAIL</th><th>STATUS</th><th></th></tr></thead><tbody>
            {loading ? <tr><td colSpan="6"><div className="empty-state"><p>Loading suppliers…</p></div></td></tr>
              : shown.length === 0 ? <tr><td colSpan="6"><div className="empty-state"><div className="empty-icon"><Truck size={23} /></div><strong>{suppliers.length === 0 ? "No suppliers yet" : "No suppliers match"}</strong><p>{suppliers.length === 0 ? "Add the companies you buy stock from." : "Try a different search or filter."}</p></div></td></tr>
              : shown.map((s) => (
                <tr key={s.id} className="clickable-row" onClick={() => { setSelected(s); setShowBank(false); }}>
                  <td><div className="product-cell"><div className="product-icon"><Truck size={17} /></div><div><strong>{s.name}</strong><small>{[s.city, s.country].filter(Boolean).join(", ") || "No location"}</small></div></div></td>
                  <td>{s.contact_person || "—"}</td><td>{s.phone}</td><td>{s.email || "—"}</td>
                  <td><SupplierStatus supplier={s} /></td>
                  <td><div className="row-actions"><button className="text-button" onClick={(e) => { e.stopPropagation(); setSelected(s); setShowBank(false); }}>View</button></div></td>
                </tr>))}
          </tbody></table></div>
        ) : (
          <div className="table-wrap"><table><thead><tr><th>WHEN</th><th>SUPPLIER</th><th>ACTION</th><th>DONE BY</th><th>DETAILS</th></tr></thead><tbody>
            {auditLog.length === 0 ? <tr><td colSpan="5"><div className="empty-state"><p>No supplier activity yet.</p></div></td></tr>
              : auditLog.map((a) => <tr key={a.id}><td>{when(a.created_at)}</td><td><strong>{a.entity_name}</strong></td><td>{ACTION_LABELS[a.action] || a.action}</td><td>{a.actor_email || "Unknown"}</td>
                <td>{Object.keys(a.details || {}).map((k) => FIELD_LABELS[k] || k).join(", ") || "—"}</td></tr>)}
          </tbody></table></div>
        )}
      </section>

      {current && (
        <div className="modal-backdrop" onMouseDown={(e) => { if (e.target === e.currentTarget) setSelected(null); }}>
          <section className="modal wide">
            <div className="modal-heading">
              <div><p className="eyebrow">SUPPLIER DETAILS</p><h2>{current.name}</h2><p className="muted"><SupplierStatus supplier={current} /></p></div>
              <button className="icon-button" onClick={() => setSelected(null)}><X size={19} /></button>
            </div>
            <dl className="detail-grid">
              <div><dt>Contact person</dt><dd>{current.contact_person || "—"}</dd></div>
              <div><dt>Phone</dt><dd><Phone size={14} /> <a href={`tel:${current.phone}`}>{current.phone}</a></dd></div>
              <div><dt>Alternative phone</dt><dd>{current.alt_phone ? <a href={`tel:${current.alt_phone}`}>{current.alt_phone}</a> : "—"}</dd></div>
              <div><dt>Email</dt><dd>{current.email ? <><Mail size={14} /> <a href={`mailto:${current.email}`}>{current.email}</a></> : "—"}</dd></div>
              <div className="span-two"><dt>Address</dt><dd>{[current.address, current.city, current.state, current.country].filter(Boolean).join(", ") || "—"}</dd></div>
              <div><dt>Website</dt><dd>{current.website ? <a href={webHref(current.website)} target="_blank" rel="noreferrer noopener">{current.website}</a> : "—"}</dd></div>
              <div><dt>Added</dt><dd>{when(current.created_at)}</dd></div>
              <div className="span-two bank-block"><dt>Bank account details</dt><dd>
                {current.bank_name || current.bank_account_name || current.bank_account_number ? (<>
                  <span>{current.bank_name || "Bank not saved"} · {current.bank_account_name || "No account name"}</span>
                  <strong className="account-number">{showBank ? current.bank_account_number || "—" : current.bank_account_number ? `•••• ${current.bank_account_number.slice(-4)}` : "—"}</strong>
                  {current.bank_account_number && <button type="button" className="text-button" onClick={() => setShowBank((v) => !v)}>{showBank ? "Hide" : "Show"}</button>}
                </>) : "Not saved"}
                <small className="muted block">Stored for reference only. Visible to the owner and managers. No payments are made from this app.</small>
              </dd></div>
              <div className="span-two"><dt>Notes</dt><dd className="pre-wrap">{current.notes || "—"}</dd></div>
            </dl>

            <div className="modal-actions detail-actions">
              {!current.archived_at && current.status === "active" && <button className="primary" onClick={() => { onCreatePurchaseOrder(current); }}><FileText size={16} /> Create purchase order</button>}
              {!current.archived_at && <button className="secondary" onClick={() => openEdit(current)}><Edit3 size={16} /> Edit</button>}
              {!current.archived_at && current.status === "active" && <button className="secondary" onClick={() => setStatus(current, "inactive")}>Mark inactive</button>}
              {!current.archived_at && current.status === "inactive" && <button className="secondary" onClick={() => setStatus(current, "active")}><RotateCcw size={16} /> Reactivate</button>}
              {!current.archived_at && <button className="secondary" onClick={() => archive(current)}><Archive size={16} /> Archive</button>}
              {current.archived_at && <button className="secondary" onClick={() => restore(current)}><RotateCcw size={16} /> Restore</button>}
            </div>

            <h3 className="subheading">Activity history</h3>
            <ul className="history-list">
              {history.length === 0 ? <li className="muted">No recorded activity.</li> : history.map((a) => (
                <li key={a.id}><strong>{ACTION_LABELS[a.action] || a.action}</strong> by {a.actor_email || "unknown"}<span>{when(a.created_at)}{Object.keys(a.details || {}).length > 0 && a.action === "updated" ? ` · ${Object.keys(a.details).map((k) => FIELD_LABELS[k] || k).join(", ")}` : ""}</span></li>))}
            </ul>
          </section>
        </div>
      )}

      {formOpen && (
        <div className="modal-backdrop" onMouseDown={(e) => { if (e.target === e.currentTarget) setFormOpen(false); }}>
          <section className="modal wide">
            <div className="modal-heading"><div><p className="eyebrow">{editing ? "EDIT SUPPLIER" : "NEW SUPPLIER"}</p><h2>{editing ? editing.name : "Add a supplier"}</h2><p className="muted">Only the company name and phone number are required.</p></div><button className="icon-button" onClick={() => setFormOpen(false)}><X size={19} /></button></div>
            <form onSubmit={save} noValidate>
              <div className="form-grid">
                <label className="span-two">Supplier / company name *<input name="name" value={form.name} onChange={change} autoFocus /></label>
                <label>Contact person<input name="contact_person" value={form.contact_person} onChange={change} /></label>
                <label>Phone number *<input name="phone" type="tel" value={form.phone} onChange={change} /></label>
                <label>Alternative phone<input name="alt_phone" type="tel" value={form.alt_phone} onChange={change} /></label>
                <label>Email address<input name="email" type="email" value={form.email} onChange={change} /></label>
                <label className="span-two">Physical address<input name="address" value={form.address} onChange={change} /></label>
                <label>City<input name="city" value={form.city} onChange={change} /></label>
                <label>State<input name="state" value={form.state} onChange={change} /></label>
                <label>Country<input name="country" value={form.country} onChange={change} /></label>
                <label>Website<input name="website" value={form.website} onChange={change} placeholder="example.com" /></label>
                <label>Bank name (optional)<input name="bank_name" value={form.bank_name} onChange={change} autoComplete="off" /></label>
                <label>Bank account name (optional)<input name="bank_account_name" value={form.bank_account_name} onChange={change} autoComplete="off" /></label>
                <label>Bank account number (optional)<input name="bank_account_number" inputMode="numeric" value={form.bank_account_number} onChange={change} autoComplete="off" /></label>
                <label>Status<select name="status" value={form.status} onChange={change}><option value="active">Active</option><option value="inactive">Inactive</option></select></label>
                <label className="span-two">Description or notes<textarea name="notes" rows="3" value={form.notes} onChange={change} /></label>
              </div>
              {formError && <div className="alert error">{formError}</div>}
              <div className="modal-actions"><button type="button" className="secondary" onClick={() => setFormOpen(false)}>Cancel</button><button className="primary" disabled={saving}>{saving ? "Saving…" : editing ? "Save changes" : "Add supplier"}</button></div>
            </form>
          </section>
        </div>
      )}
    </>
  );
}
