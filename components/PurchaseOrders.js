"use client";

import { useCallback, useEffect, useMemo, useState } from "react";
import { Check, CirclePlus, Clock, FileText, Mail, Phone, ShieldCheck, Trash2, Truck, X } from "lucide-react";
import { supabase } from "@/lib/supabase";
import { tracked } from "@/lib/tracker";

const money = (value) => new Intl.NumberFormat("en-NG", { style: "currency", currency: "NGN", maximumFractionDigits: 2 }).format(Number(value || 0));
const day = (value) => (value ? new Date(value).toLocaleDateString("en-NG", { dateStyle: "medium" }) : "—");
const blankLine = () => ({ key: crypto.randomUUID(), item_id: "", item_name: "", quantity: "1", unit_cost: "" });
const STATUS = {
  draft: ["neutral", "Draft"], pending_approval: ["info", "Awaiting approval"], approved: ["healthy", "Approved"],
  rejected: ["low", "Rejected"], ordered: ["info", "Ordered"], received: ["healthy", "Received"], cancelled: ["low", "Cancelled"]
};

function friendlyError(error) {
  if (error?.code === "42501" || /row-level security|permission denied/i.test(error?.message || "")) return "You don't have permission to do that.";
  if (error?.code === "42P01" || error?.code === "PGRST202" || /schema cache/i.test(error?.message || "")) return "Setup is incomplete. Run supabase/roles-approvals.sql in the Supabase SQL Editor.";
  return error?.message || "Something went wrong.";
}

function StatusPill({ status }) {
  const [tone, label] = STATUS[status] || ["neutral", status];
  return <span className={`status ${tone}`}><span /> {label}</span>;
}

function prepareLines(lines) {
  return lines.map((l) => ({ item_id: l.item_id || null, item_name: l.item_name.trim(), quantity: Number(l.quantity), unit_cost: l.unit_cost === "" ? 0 : Number(l.unit_cost) }));
}

function lineProblem(prepared) {
  if (prepared.some((l) => !l.item_name)) return "Every line needs an item.";
  if (prepared.some((l) => !Number.isInteger(l.quantity) || l.quantity < 1)) return "Quantities must be whole numbers of 1 or more.";
  if (prepared.some((l) => Number.isNaN(l.unit_cost) || l.unit_cost < 0)) return "Costs can't be negative.";
  return "";
}

function LineEditor({ lines, setLines, items }) {
  const setLine = (key, changes) => setLines((all) => all.map((l) => (l.key === key ? { ...l, ...changes } : l)));
  return (
    <>
      <div className="po-lines">
        {lines.map((l) => (
          <div className="po-line" key={l.key}>
            <select value={l.item_id} onChange={(e) => { const item = items.find((i) => i.id === e.target.value); setLine(l.key, { item_id: e.target.value, item_name: item ? item.name : "" }); }} aria-label="Inventory item">
              <option value="">Other item (type a name)</option>
              {items.map((i) => <option key={i.id} value={i.id}>{i.name}{i.sku ? ` · ${i.sku}` : ""}</option>)}
            </select>
            <input placeholder="Item name" value={l.item_name} disabled={Boolean(l.item_id)} onChange={(e) => setLine(l.key, { item_name: e.target.value })} aria-label="Item name" />
            <input type="number" min="1" step="1" placeholder="Qty" value={l.quantity} onChange={(e) => setLine(l.key, { quantity: e.target.value })} aria-label="Quantity" />
            <input type="number" min="0" step="0.01" placeholder="Unit cost" value={l.unit_cost} onChange={(e) => setLine(l.key, { unit_cost: e.target.value })} aria-label="Expected unit cost" />
            <button type="button" className="icon-button" disabled={lines.length === 1} onClick={() => setLines((all) => all.filter((x) => x.key !== l.key))} title="Remove line"><Trash2 size={16} /></button>
          </div>))}
      </div>
      <button type="button" className="text-button" onClick={() => setLines((all) => [...all, blankLine()])}>+ Add another item</button>
    </>
  );
}

const sumLines = (lines) => lines.reduce((sum, l) => sum + (Number(l.quantity) || 0) * (Number(l.unit_cost) || 0), 0);

export default function PurchaseOrders({ workspace, items, initialSupplierId, onInitialHandled, onGoSuppliers, onChanged }) {
  const isOwner = workspace.role === "owner";
  const [orders, setOrders] = useState([]);
  const [suppliers, setSuppliers] = useState([]);
  const [limit, setLimit] = useState(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState("");
  const [notice, setNotice] = useState("");
  const [open, setOpen] = useState(false);
  const [supplierId, setSupplierId] = useState("");
  const [showInactive, setShowInactive] = useState(false);
  const [expected, setExpected] = useState("");
  const [notes, setNotes] = useState("");
  const [lines, setLines] = useState([blankLine()]);
  const [saving, setSaving] = useState(false);
  const [formError, setFormError] = useState("");
  const [detailId, setDetailId] = useState(null);
  const [review, setReview] = useState(null); // owner's editable copy of a pending request

  const load = useCallback(async () => {
    if (!supabase) return;
    setLoading(true);
    const [orderResult, supplierResult, settingsResult] = await Promise.all([
      tracked("purchase_orders.select", "GET", () => supabase.from("purchase_orders").select("*, purchase_order_lines(*)")
        .eq("business_id", workspace.business_id).order("created_at", { ascending: false })),
      tracked("suppliers.select", "GET", () => supabase.from("suppliers").select("*")
        .eq("business_id", workspace.business_id).is("archived_at", null).order("name")),
      supabase.from("business_settings").select("purchase_approval_limit").eq("business_id", workspace.business_id).maybeSingle()
    ]);
    const failed = orderResult.error || supplierResult.error;
    if (failed) setError(friendlyError(failed));
    else { setError(""); setOrders(orderResult.data || []); setSuppliers(supplierResult.data || []); }
    setLimit(settingsResult.data?.purchase_approval_limit ?? null);
    setLoading(false);
    onChanged?.();
  }, [workspace.business_id]);

  useEffect(() => { load(); }, [load]);

  function openNew(preselect = "") {
    setSupplierId(preselect); setShowInactive(false); setExpected(""); setNotes(""); setLines([blankLine()]); setFormError(""); setOpen(true);
  }
  useEffect(() => {
    if (initialSupplierId) { openNew(initialSupplierId); onInitialHandled?.(); }
  }, [initialSupplierId]);

  const selectable = useMemo(() => suppliers.filter((s) => s.status === "active" || (showInactive && s.status === "inactive")), [suppliers, showInactive]);
  const chosen = suppliers.find((s) => s.id === supplierId) || null;
  const supplierById = useMemo(() => Object.fromEntries(suppliers.map((s) => [s.id, s])), [suppliers]);
  const detail = orders.find((o) => o.id === detailId) || null;
  const formTotal = sumLines(lines);
  const overLimit = !isOwner && limit !== null && formTotal > Number(limit);
  const pendingCount = orders.filter((o) => o.status === "pending_approval").length;

  function openDetail(order) {
    setDetailId(order.id);
    if (isOwner && order.status === "pending_approval") {
      setReview({
        dirty: false, notes: order.notes || "", expected: order.expected_date || "", decision: "",
        lines: (order.purchase_order_lines || []).map((l) => ({ key: l.id, item_id: l.item_id || "", item_name: l.item_name, quantity: String(l.quantity), unit_cost: String(l.unit_cost) }))
      });
    } else setReview(null);
  }
  function closeDetail() { setDetailId(null); setReview(null); }

  async function create(event) {
    event.preventDefault();
    if (!chosen) return setFormError("Choose a supplier from the directory.");
    const prepared = prepareLines(lines);
    const problem = lineProblem(prepared);
    if (problem) return setFormError(problem);
    setSaving(true); setFormError("");
    const { data, error: rpcError } = await tracked("purchase_orders.create", "POST", () => supabase.rpc("create_purchase_order", {
      p_supplier_id: chosen.id, p_notes: notes, p_expected_date: expected || null, p_lines: prepared, p_allow_inactive: chosen.status !== "active"
    }));
    setSaving(false);
    if (rpcError) return setFormError(friendlyError(rpcError));
    setOpen(false);
    setNotice(data?.status === "pending_approval"
      ? `${data.po_number} is above the approval limit, so it was sent to the owner for approval.`
      : `${data?.po_number || "Purchase order"} created for ${chosen.name}.`);
    await load();
  }

  async function setStatus(order, status) {
    const { error: updateError } = await tracked("purchase_orders.update", "PATCH", () => supabase.from("purchase_orders").update({ status }).eq("id", order.id));
    if (updateError) return setError(friendlyError(updateError));
    setNotice(`${order.po_number} marked ${STATUS[status]?.[1].toLowerCase() || status}.`);
    await load();
  }

  async function decide(decision) {
    if (!detail || !review) return;
    let payloadLines = null;
    if (review.dirty) {
      const prepared = prepareLines(review.lines);
      const problem = lineProblem(prepared);
      if (problem) return setError(problem);
      payloadLines = prepared;
    }
    if (decision === "reject" && !review.decision.trim() && !window.confirm("Reject this request without a note?")) return;
    const { error: rpcError } = await tracked("purchase_orders.review", "POST", () => supabase.rpc("review_purchase_order", {
      p_po_id: detail.id, p_decision: decision, p_lines: payloadLines, p_notes: review.notes, p_expected_date: review.expected || null, p_note: review.decision
    }));
    if (rpcError) return setError(friendlyError(rpcError));
    setNotice(decision === "approve" ? `${detail.po_number} approved.` : decision === "reject" ? `${detail.po_number} rejected.` : "Changes saved.");
    if (decision !== "save") closeDetail();
    await load();
    if (decision === "save") setReview((r) => ({ ...r, dirty: false }));
  }

  return (
    <>
      {error && <div className="alert error global-alert"><span>{error}</span><button onClick={() => setError("")}><X size={16} /></button></div>}
      {notice && <div className="alert success global-alert"><Check size={16} /> {notice}<button onClick={() => setNotice("")}><X size={16} /></button></div>}
      {isOwner && pendingCount > 0 && <div className="alert approval-banner"><ShieldCheck size={17} /> {pendingCount} purchase {pendingCount === 1 ? "request is" : "requests are"} waiting for your approval.</div>}

      <section className="panel inventory-panel">
        <div className="panel-heading inventory-heading">
          <div><h2>Purchase orders</h2><p className="muted">{orders.length} {orders.length === 1 ? "order" : "orders"}{limit !== null ? ` · orders above ${money(limit)} need the owner's approval` : " · no approval limit set"}</p></div>
          <div className="filters"><button className="primary" onClick={() => openNew()}><CirclePlus size={17} /> New purchase order</button></div>
        </div>
        <div className="table-wrap"><table><thead><tr><th>ORDER</th><th>SUPPLIER</th><th>ITEMS</th><th>EST. TOTAL</th><th>EXPECTED</th><th>STATUS</th><th></th></tr></thead><tbody>
          {loading ? <tr><td colSpan="7"><div className="empty-state"><p>Loading purchase orders…</p></div></td></tr>
            : orders.length === 0 ? <tr><td colSpan="7"><div className="empty-state"><div className="empty-icon"><FileText size={23} /></div><strong>No purchase orders yet</strong><p>Create one by choosing a supplier from your directory.</p></div></td></tr>
            : orders.map((o) => {
              const live = supplierById[o.supplier_id];
              return (
                <tr key={o.id} className="clickable-row" onClick={() => openDetail(o)}>
                  <td><strong>{o.po_number}</strong><small className="table-sub">{day(o.created_at)}</small></td>
                  <td>{o.supplier_name}{(!live || live.status !== "active") && <small className="table-sub">{live ? "Supplier now inactive" : "Supplier archived"}</small>}</td>
                  <td>{(o.purchase_order_lines || []).length}</td><td>{money(o.total_estimate)}</td><td>{day(o.expected_date)}</td>
                  <td><StatusPill status={o.status} /></td>
                  <td><div className="row-actions"><button className="text-button" onClick={(e) => { e.stopPropagation(); openDetail(o); }}>{isOwner && o.status === "pending_approval" ? "Review" : "View"}</button></div></td>
                </tr>);
            })}
        </tbody></table></div>
      </section>

      {open && (
        <div className="modal-backdrop" onMouseDown={(e) => { if (e.target === e.currentTarget) setOpen(false); }}>
          <section className="modal wide">
            <div className="modal-heading"><div><p className="eyebrow">NEW PURCHASE ORDER</p><h2>Order from a supplier</h2></div><button className="icon-button" onClick={() => setOpen(false)}><X size={19} /></button></div>
            <form onSubmit={create} noValidate>
              <div className="form-grid">
                <label className="span-two">Supplier *
                  <select value={supplierId} onChange={(e) => setSupplierId(e.target.value)}>
                    <option value="">Choose a supplier…</option>
                    {selectable.map((s) => <option key={s.id} value={s.id}>{s.name}{s.status !== "active" ? " (inactive)" : ""}</option>)}
                  </select>
                </label>
                <div className="span-two supplier-picker-note">
                  <label className="check-label"><input type="checkbox" checked={showInactive} onChange={(e) => setShowInactive(e.target.checked)} /> Show inactive suppliers</label>
                  <button type="button" className="text-button" onClick={() => { setOpen(false); onGoSuppliers(); }}>Supplier not listed? Add a new supplier</button>
                </div>
              </div>
              {chosen && (
                <div className="supplier-card">
                  <strong><Truck size={15} /> {chosen.name}</strong>
                  {chosen.status !== "active" && <p className="warn-text">This supplier is inactive. Ordering from it is allowed only because you chose to show inactive suppliers.</p>}
                  <p>{chosen.contact_person || "No contact person saved"}</p>
                  <p><Phone size={13} /> {chosen.phone}{chosen.alt_phone ? ` · ${chosen.alt_phone}` : ""}</p>
                  {chosen.email && <p><Mail size={13} /> {chosen.email}</p>}
                  {[chosen.address, chosen.city, chosen.state, chosen.country].some(Boolean) && <p>{[chosen.address, chosen.city, chosen.state, chosen.country].filter(Boolean).join(", ")}</p>}
                </div>
              )}
              <h3 className="subheading">Items to order</h3>
              <LineEditor lines={lines} setLines={setLines} items={items} />
              <div className="form-grid po-meta">
                <label>Expected delivery date<input type="date" value={expected} onChange={(e) => setExpected(e.target.value)} /></label>
                <div className="po-total"><span>Estimated total</span><strong>{money(formTotal)}</strong></div>
                <label className="span-two">Notes<textarea rows="2" value={notes} onChange={(e) => setNotes(e.target.value)} /></label>
              </div>
              {overLimit && <div className="alert approval-banner"><ShieldCheck size={17} /> This is above the approval limit of {money(limit)}. It will be sent to the owner for approval before it can be ordered.</div>}
              {formError && <div className="alert error">{formError}</div>}
              <div className="modal-actions"><button type="button" className="secondary" onClick={() => setOpen(false)}>Cancel</button><button className="primary" disabled={saving}>{saving ? "Creating…" : overLimit ? "Submit for approval" : "Create purchase order"}</button></div>
            </form>
          </section>
        </div>
      )}

      {detail && (
        <div className="modal-backdrop" onMouseDown={(e) => { if (e.target === e.currentTarget) closeDetail(); }}>
          <section className="modal wide">
            <div className="modal-heading"><div><p className="eyebrow">PURCHASE ORDER</p><h2>{detail.po_number}</h2><p className="muted"><StatusPill status={detail.status} />{detail.edited_by_owner && <span className="edited-tag">Edited by owner</span>}</p></div><button className="icon-button" onClick={closeDetail}><X size={19} /></button></div>
            <div className="supplier-card">
              <strong><Truck size={15} /> {detail.supplier_name}</strong>
              <p>{detail.supplier_contact_person || "No contact person saved"}</p>
              <p><Phone size={13} /> <a href={`tel:${detail.supplier_phone}`}>{detail.supplier_phone}</a></p>
              {detail.supplier_email && <p><Mail size={13} /> <a href={`mailto:${detail.supplier_email}`}>{detail.supplier_email}</a></p>}
              {detail.supplier_address && <p>{detail.supplier_address}</p>}
              <small className="muted">Contact details as they were when this order was created.</small>
            </div>

            {detail.status === "pending_approval" && !isOwner && <div className="alert approval-banner"><Clock size={17} /> Waiting for the owner's approval. This order is above the {limit !== null ? money(limit) : "approval"} limit and can't be placed until it is approved.</div>}
            {detail.reviewed_at && <div className={`alert ${detail.status === "rejected" ? "error" : "success"}`}>{detail.status === "rejected" ? "Rejected" : "Approved"} on {day(detail.reviewed_at)}{detail.decision_note ? `: ${detail.decision_note}` : "."}</div>}

            {review ? (
              <>
                <h3 className="subheading">Review request</h3>
                <p className="muted">Change anything you want before approving. Your changes are saved with the order and recorded in the audit trail.</p>
                <LineEditor lines={review.lines} items={items} setLines={(updater) => setReview((r) => ({ ...r, dirty: true, lines: typeof updater === "function" ? updater(r.lines) : updater }))} />
                <div className="form-grid po-meta">
                  <label>Expected delivery date<input type="date" value={review.expected} onChange={(e) => setReview((r) => ({ ...r, expected: e.target.value }))} /></label>
                  <div className="po-total"><span>Estimated total</span><strong>{money(sumLines(review.lines))}</strong></div>
                  <label className="span-two">Order notes<textarea rows="2" value={review.notes} onChange={(e) => setReview((r) => ({ ...r, notes: e.target.value }))} /></label>
                  <label className="span-two">Note to the manager (optional)<input value={review.decision} onChange={(e) => setReview((r) => ({ ...r, decision: e.target.value }))} placeholder="Reason for your decision" /></label>
                </div>
                <div className="modal-actions detail-actions">
                  <button className="primary" onClick={() => decide("approve")}>Approve</button>
                  <button className="secondary" onClick={() => decide("save")}>Save changes</button>
                  <button className="secondary" onClick={() => decide("reject")}>Reject</button>
                </div>
              </>
            ) : (
              <>
                <div className="table-wrap"><table><thead><tr><th>ITEM</th><th>QTY</th><th>UNIT COST</th><th>LINE TOTAL</th></tr></thead><tbody>
                  {(detail.purchase_order_lines || []).map((l) => <tr key={l.id}><td><strong>{l.item_name}</strong></td><td>{l.quantity}</td><td>{money(l.unit_cost)}</td><td>{money(l.quantity * l.unit_cost)}</td></tr>)}
                </tbody></table></div>
                <p className="po-total-line">Estimated total <strong>{money(detail.total_estimate)}</strong></p>
                <p className="muted">Created {day(detail.created_at)} · Expected {day(detail.expected_date)}{detail.notes ? ` · ${detail.notes}` : ""}</p>
              </>
            )}

            <div className="modal-actions detail-actions">
              {(detail.status === "draft" || detail.status === "approved") && <button className="primary" onClick={() => setStatus(detail, "ordered")}>Mark as ordered</button>}
              {detail.status === "ordered" && <button className="primary" onClick={() => setStatus(detail, "received")}>Mark as received</button>}
              {["draft", "approved", "ordered", "pending_approval"].includes(detail.status) && <button className="secondary" onClick={() => window.confirm(`${detail.status === "pending_approval" ? "Withdraw" : "Cancel"} ${detail.po_number}?`) && setStatus(detail, "cancelled")}>{detail.status === "pending_approval" ? "Withdraw request" : "Cancel order"}</button>}
            </div>
          </section>
        </div>
      )}
    </>
  );
}
