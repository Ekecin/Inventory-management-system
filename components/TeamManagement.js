"use client";

import { useCallback, useEffect, useState } from "react";
import { Check, CirclePlus, ShieldCheck, UserCog, Users, X } from "lucide-react";
import { supabase } from "@/lib/supabase";
import { tracked } from "@/lib/tracker";

export const PERMISSIONS = [
  ["items_add", "Add inventory items"],
  ["items_edit", "Edit inventory items"],
  ["items_delete", "Delete inventory items"],
  ["sales_record", "Record sales"],
  ["sales_view", "View all sales"]
];
const PERM_LABEL = Object.fromEntries(PERMISSIONS);
const ROLE_ORDER = { owner: 0, manager: 1, employee: 2 };
const money = (value) => new Intl.NumberFormat("en-NG", { style: "currency", currency: "NGN", maximumFractionDigits: 0 }).format(Number(value || 0));

function friendlyError(error) {
  if (error?.code === "42501" || /permission denied/i.test(error?.message || "")) return "You don't have permission to do that.";
  if (error?.code === "PGRST202" || /schema cache/i.test(error?.message || "")) return "Setup is incomplete. Run supabase/roles-approvals.sql in the Supabase SQL Editor.";
  return error?.message || "Something went wrong.";
}

function PermissionPicker({ value, onChange }) {
  const toggle = (key) => onChange(value.includes(key) ? value.filter((k) => k !== key) : [...value, key]);
  return (
    <div className="perm-grid">
      {PERMISSIONS.map(([key, label]) => (
        <label key={key} className="check-label"><input type="checkbox" checked={value.includes(key)} onChange={() => toggle(key)} /> {label}</label>
      ))}
    </div>
  );
}

export default function TeamManagement({ workspace, userId }) {
  const isOwner = workspace.role === "owner";
  const [team, setTeam] = useState([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState("");
  const [notice, setNotice] = useState("");
  const [limit, setLimit] = useState(null);
  const [limitInput, setLimitInput] = useState("");
  const [addOpen, setAddOpen] = useState(false);
  const [form, setForm] = useState({ email: "", role: "employee", permissions: [] });
  const [formError, setFormError] = useState("");
  const [busy, setBusy] = useState(false);
  const [editing, setEditing] = useState(null);
  const [editPerms, setEditPerms] = useState([]);

  const load = useCallback(async () => {
    if (!supabase) return;
    setLoading(true);
    const [teamResult, settingsResult] = await Promise.all([
      tracked("team.list", "GET", () => supabase.rpc("list_team")),
      supabase.from("business_settings").select("purchase_approval_limit").eq("business_id", workspace.business_id).maybeSingle()
    ]);
    if (teamResult.error) setError(friendlyError(teamResult.error)); else { setError(""); setTeam(teamResult.data || []); }
    const current = settingsResult.data?.purchase_approval_limit ?? null;
    setLimit(current); setLimitInput(current === null ? "" : String(current));
    setLoading(false);
  }, [workspace.business_id]);

  useEffect(() => { load(); }, [load]);

  async function run(name, call, message) {
    setError("");
    const { data, error: rpcError } = await tracked(name, "POST", call);
    if (rpcError) { setError(friendlyError(rpcError)); return null; }
    if (message) setNotice(typeof message === "function" ? message(data) : message);
    await load();
    return data ?? true;
  }

  async function addMember(event) {
    event.preventDefault();
    if (!/^\S+@\S+\.\S+$/.test(form.email.trim())) return setFormError("Enter a valid email address.");
    setBusy(true); setFormError("");
    const { data, error: rpcError } = await tracked("team.add", "POST", () => supabase.rpc("add_team_member", {
      p_email: form.email.trim(), p_role: form.role, p_permissions: form.role === "employee" ? form.permissions : []
    }));
    setBusy(false);
    if (rpcError) return setFormError(friendlyError(rpcError));
    setAddOpen(false);
    setNotice(data === "invited" ? `${form.email.trim()} has no account yet. They will join your team automatically when they sign up with this email.` : `${form.email.trim()} was added to your team.`);
    await load();
  }

  const saveLimit = () => {
    const value = limitInput.trim() === "" ? null : Number(limitInput);
    if (value !== null && (Number.isNaN(value) || value < 0)) return setError("Enter a limit of 0 or more, or leave it empty for no limit.");
    run("team.limit", () => supabase.rpc("set_purchase_limit", { p_limit: value }), value === null ? "Approval limit removed." : `Approval limit set to ${money(value)}.`);
  };

  const sorted = [...team].sort((a, b) => (a.is_pending - b.is_pending) || (ROLE_ORDER[a.member_role] - ROLE_ORDER[b.member_role]) || a.member_email.localeCompare(b.member_email));

  return (
    <>
      {error && <div className="alert error global-alert"><span>{error}</span><button onClick={() => setError("")}><X size={16} /></button></div>}
      {notice && <div className="alert success global-alert"><Check size={16} /> {notice}<button onClick={() => setNotice("")}><X size={16} /></button></div>}

      <section className="panel limit-card">
        <div className="panel-heading"><div><h2><ShieldCheck size={18} /> Purchase approval limit</h2>
          <p className="muted">Purchase orders from managers above this amount are held until the owner approves them. Orders placed by the owner never need approval.</p></div></div>
        {isOwner ? (
          <div className="limit-row">
            <label>Limit (NGN)<input type="number" min="0" step="1" value={limitInput} onChange={(e) => setLimitInput(e.target.value)} placeholder="No limit set" /></label>
            <button className="primary" onClick={saveLimit}>Save limit</button>
          </div>
        ) : <p className="limit-readout">{limit === null ? "No limit has been set by the owner." : <>Current limit: <strong>{money(limit)}</strong></>}</p>}
      </section>

      <section className="panel inventory-panel">
        <div className="panel-heading inventory-heading">
          <div><h2>Team</h2><p className="muted">{isOwner ? "You can add managers and employees." : "You can add employees and choose their special permissions."}</p></div>
          <div className="filters"><button className="primary" onClick={() => { setForm({ email: "", role: "employee", permissions: [] }); setFormError(""); setAddOpen(true); }}><CirclePlus size={17} /> Add team member</button></div>
        </div>
        <div className="table-wrap"><table><thead><tr><th>PERSON</th><th>ROLE</th><th>SPECIAL PERMISSIONS</th><th></th></tr></thead><tbody>
          {loading ? <tr><td colSpan="4"><div className="empty-state"><p>Loading team…</p></div></td></tr>
            : sorted.map((m) => {
              const self = m.member_id === userId;
              const canEditPerms = m.member_role === "employee" && !m.is_pending;
              const canRemove = !m.is_pending && !self && m.member_role !== "owner" && (isOwner || m.member_role === "employee");
              return (
                <tr key={m.member_id || m.member_email}>
                  <td><strong>{m.member_email}</strong>{self && <small className="table-sub">You</small>}</td>
                  <td>{m.is_pending ? <span className="status info"><span /> Invited ({m.member_role})</span> : <span className={`status ${m.member_role === "owner" ? "healthy" : m.member_role === "manager" ? "info" : "neutral"}`}><span /> {m.member_role[0].toUpperCase() + m.member_role.slice(1)}</span>}</td>
                  <td>{m.member_role === "employee" ? (m.member_permissions.length === 0 ? <span className="muted">View inventory only</span> : <div className="chips">{m.member_permissions.map((p) => <span className="chip" key={p}>{PERM_LABEL[p] || p}</span>)}</div>) : <span className="muted">Full access</span>}</td>
                  <td><div className="row-actions">
                    {canEditPerms && <button className="text-button" onClick={() => { setEditing(m); setEditPerms(m.member_permissions); }}>Permissions</button>}
                    {isOwner && !m.is_pending && m.member_role === "employee" && <button className="text-button" onClick={() => window.confirm(`Make ${m.member_email} a manager? Managers can see suppliers, purchase orders and the audit trail.`) && run("team.role", () => supabase.rpc("set_member_role", { p_user_id: m.member_id, p_role: "manager" }), "Role updated to manager.")}><UserCog size={14} /> Make manager</button>}
                    {isOwner && !m.is_pending && m.member_role === "manager" && <button className="text-button" onClick={() => run("team.role", () => supabase.rpc("set_member_role", { p_user_id: m.member_id, p_role: "employee" }), "Role updated to employee.")}>Make employee</button>}
                    {m.is_pending && <button className="text-button" onClick={() => run("team.cancel", () => supabase.rpc("cancel_invite", { p_email: m.member_email }), "Invitation cancelled.")}>Cancel invite</button>}
                    {canRemove && <button className="text-button danger-text" onClick={() => window.confirm(`Remove ${m.member_email} from your team?`) && run("team.remove", () => supabase.rpc("remove_team_member", { p_user_id: m.member_id }), "Team member removed.")}>Remove</button>}
                  </div></td>
                </tr>);
            })}
        </tbody></table></div>
        <div className="role-help"><Users size={15} /> Employees can view inventory. Everything else is a special permission you choose. Suppliers, purchase orders, the team and the audit trail are never available to employees.</div>
      </section>

      {addOpen && (
        <div className="modal-backdrop" onMouseDown={(e) => { if (e.target === e.currentTarget) setAddOpen(false); }}>
          <section className="modal">
            <div className="modal-heading"><div><p className="eyebrow">TEAM</p><h2>Add a team member</h2><p className="muted">If they don't have an account yet, they'll be added automatically when they sign up with this email.</p></div><button className="icon-button" onClick={() => setAddOpen(false)}><X size={19} /></button></div>
            <form onSubmit={addMember} noValidate>
              <div className="form-grid">
                <label className="span-two">Email address<input type="email" value={form.email} onChange={(e) => setForm((f) => ({ ...f, email: e.target.value }))} autoFocus /></label>
                <label className="span-two">Role<select value={form.role} onChange={(e) => setForm((f) => ({ ...f, role: e.target.value }))}>
                  <option value="employee">Employee</option>{isOwner && <option value="manager">Manager</option>}
                </select></label>
              </div>
              {form.role === "employee" && <><h3 className="subheading">Special permissions (optional)</h3><PermissionPicker value={form.permissions} onChange={(permissions) => setForm((f) => ({ ...f, permissions }))} /></>}
              {form.role === "manager" && <p className="muted">Managers get full access to inventory, sales, suppliers, purchase orders and the audit trail.</p>}
              {formError && <div className="alert error">{formError}</div>}
              <div className="modal-actions"><button type="button" className="secondary" onClick={() => setAddOpen(false)}>Cancel</button><button className="primary" disabled={busy}>{busy ? "Adding…" : "Add to team"}</button></div>
            </form>
          </section>
        </div>
      )}

      {editing && (
        <div className="modal-backdrop" onMouseDown={(e) => { if (e.target === e.currentTarget) setEditing(null); }}>
          <section className="modal">
            <div className="modal-heading"><div><p className="eyebrow">SPECIAL PERMISSIONS</p><h2>{editing.member_email}</h2></div><button className="icon-button" onClick={() => setEditing(null)}><X size={19} /></button></div>
            <PermissionPicker value={editPerms} onChange={setEditPerms} />
            <div className="modal-actions"><button className="secondary" onClick={() => setEditing(null)}>Cancel</button>
              <button className="primary" onClick={async () => { const ok = await run("team.permissions", () => supabase.rpc("set_member_permissions", { p_user_id: editing.member_id, p_permissions: editPerms }), "Permissions updated."); if (ok) setEditing(null); }}>Save permissions</button></div>
          </section>
        </div>
      )}
    </>
  );
}
