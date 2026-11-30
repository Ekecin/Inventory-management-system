-- Gratitude Technologies Inventory: Roles, Permissions, Audit Trail and Purchase Approvals
-- Run once in Supabase Dashboard > SQL Editor, AFTER schema.sql, sales.sql and suppliers.sql.
--
-- Roles
--   owner    : the business owner. Everything, plus: assigns managers, sets the purchase
--              limit, approves/edits/rejects purchases above that limit.
--   manager  : full inventory + supplier + purchase order access, sees the audit trail,
--              adds employees and grants them special permissions. Cannot add managers.
--   employee : sees inventory. Anything more is a special permission a manager/owner grants:
--              items_add, items_edit, items_delete, sales_record, sales_view.
--              Employees can NEVER reach suppliers, purchase orders, team or audit data.
-- All rules are enforced by the database (row-level security, triggers and functions),
-- so they hold even if someone bypasses the app and calls the API directly.

------------------------------------------------------------------------
-- 1. Roles and permissions
------------------------------------------------------------------------
alter table public.business_members drop constraint if exists business_members_role_check;
alter table public.business_members
  add constraint business_members_role_check check (role in ('owner', 'manager', 'employee'));

alter table public.business_members add column if not exists permissions text[] not null default '{}';

alter table public.business_members drop constraint if exists business_members_permissions_check;
alter table public.business_members
  add constraint business_members_permissions_check
  check (permissions <@ array['items_add', 'items_edit', 'items_delete', 'sales_record', 'sales_view']::text[]);

-- Whoever created a business is its owner.
update public.business_members m set role = 'owner'
from public.businesses b
where b.id = m.business_id and b.created_by = m.user_id and m.role = 'manager';

update public.business_members m set role = 'owner'
where m.role = 'manager'
  and not exists (select 1 from public.business_members o where o.business_id = m.business_id and o.role = 'owner')
  and m.created_at = (select min(x.created_at) from public.business_members x where x.business_id = m.business_id and x.role = 'manager');

create unique index if not exists business_members_one_owner on public.business_members (business_id) where role = 'owner';

-- Every existing account gets its own business with itself as owner (if it has none yet).
do $$
declare r record; v_bid uuid;
begin
  for r in select u.id, u.email from auth.users u
           where not exists (select 1 from public.business_members m where m.user_id = u.id)
  loop
    insert into public.businesses (name, created_by)
    values (coalesce(nullif(split_part(r.email, '@', 1), ''), 'My') || '''s business', r.id)
    returning id into v_bid;
    insert into public.business_members (business_id, user_id, role) values (v_bid, r.id, 'owner');
  end loop;
end $$;

create or replace function public.my_business_id()
returns uuid language sql stable security definer set search_path = public as $$
  select business_id from public.business_members where user_id = auth.uid() limit 1;
$$;

-- "Manager" access now means owner or manager.
create or replace function public.is_business_manager(p_business_id uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.business_members m
    where m.business_id = p_business_id and m.user_id = auth.uid() and m.role in ('owner', 'manager'));
$$;

create or replace function public.is_business_owner(p_business_id uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.business_members m
    where m.business_id = p_business_id and m.user_id = auth.uid() and m.role = 'owner');
$$;

-- Owners and managers have every permission; employees only the ones granted to them.
create or replace function public.has_permission(p_business_id uuid, p_permission text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.business_members m
    where m.business_id = p_business_id and m.user_id = auth.uid()
      and (m.role in ('owner', 'manager') or p_permission = any (m.permissions)));
$$;

create table if not exists public.team_invites (
  business_id uuid not null references public.businesses(id) on delete cascade,
  email text not null,
  role text not null check (role in ('manager', 'employee')),
  permissions text[] not null default '{}' check (permissions <@ array['items_add', 'items_edit', 'items_delete', 'sales_record', 'sales_view']::text[]),
  invited_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  primary key (business_id, email)
);
alter table public.team_invites enable row level security;
revoke all on public.team_invites from anon, authenticated;

------------------------------------------------------------------------
-- 2. Audit trail (one log for everything, readable by owner/managers only)
------------------------------------------------------------------------
create table if not exists public.audit_log (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references public.businesses(id) on delete cascade,
  actor_id uuid,
  actor_email text,
  actor_role text,
  entity_type text not null,
  action text not null,
  entity_id uuid,
  entity_name text,
  details jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);
create index if not exists audit_log_business_idx on public.audit_log (business_id, created_at desc);
create index if not exists audit_log_entity_idx on public.audit_log (entity_id, created_at desc);

alter table public.audit_log enable row level security;
drop policy if exists "Managers read audit log" on public.audit_log;
create policy "Managers read audit log" on public.audit_log for select to authenticated
  using (public.is_business_manager(business_id));
revoke all on public.audit_log from anon;
revoke insert, update, delete on public.audit_log from authenticated;

-- Only database triggers and functions can write the log. Nobody can forge or erase entries from the app.
create or replace function public.log_audit(
  p_business uuid, p_entity_type text, p_action text, p_entity_id uuid, p_entity_name text,
  p_details jsonb default '{}'::jsonb
) returns void language plpgsql security definer set search_path = public as $$
declare v_email text; v_role text;
begin
  select u.email into v_email from auth.users u where u.id = auth.uid();
  select m.role into v_role from public.business_members m where m.user_id = auth.uid() and m.business_id = p_business;
  insert into public.audit_log (business_id, actor_id, actor_email, actor_role, entity_type, action, entity_id, entity_name, details)
  values (p_business, auth.uid(), v_email, v_role, p_entity_type, p_action, p_entity_id, p_entity_name, coalesce(p_details, '{}'::jsonb));
end;
$$;
revoke all on function public.log_audit(uuid, text, text, uuid, text, jsonb) from public, anon, authenticated;

-- Bring over the earlier supplier-only audit history.
do $$
begin
  if to_regclass('public.supplier_audit_log') is not null then
    insert into public.audit_log (business_id, actor_id, actor_email, entity_type, action, entity_id, entity_name, details, created_at)
    select business_id, actor_id, actor_email, 'supplier', action, supplier_id, supplier_name, changes, created_at
    from public.supplier_audit_log;
    drop table public.supplier_audit_log;
  end if;
end $$;

------------------------------------------------------------------------
-- 3. Inventory and sales now belong to the business (shared by its team)
------------------------------------------------------------------------
alter table public.inventory_items add column if not exists business_id uuid references public.businesses(id) on delete cascade;
update public.inventory_items i set business_id = m.business_id
  from public.business_members m where m.user_id = i.user_id and i.business_id is null;
alter table public.inventory_items alter column business_id set not null;
create index if not exists inventory_items_business_idx on public.inventory_items (business_id);

alter table public.sales add column if not exists business_id uuid references public.businesses(id) on delete cascade;
update public.sales s set business_id = m.business_id
  from public.business_members m where m.user_id = s.user_id and s.business_id is null;
alter table public.sales alter column business_id set not null;
create index if not exists sales_business_idx on public.sales (business_id, created_at desc);

create or replace function public.inventory_items_before_write()
returns trigger language plpgsql security invoker set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    new.business_id := public.my_business_id();
    if new.business_id is null then raise exception 'You are not part of a business'; end if;
  else
    new.business_id := old.business_id;
    new.user_id := old.user_id;
  end if;
  return new;
end;
$$;
drop trigger if exists inventory_items_before_write on public.inventory_items;
create trigger inventory_items_before_write before insert or update on public.inventory_items
  for each row execute function public.inventory_items_before_write();

drop policy if exists "Users can read their own inventory" on public.inventory_items;
drop policy if exists "Users can add their own inventory" on public.inventory_items;
drop policy if exists "Users can update their own inventory" on public.inventory_items;
drop policy if exists "Users can delete their own inventory" on public.inventory_items;
drop policy if exists "Team reads inventory" on public.inventory_items;
drop policy if exists "Permitted members add inventory" on public.inventory_items;
drop policy if exists "Permitted members edit inventory" on public.inventory_items;
drop policy if exists "Permitted members delete inventory" on public.inventory_items;

create policy "Team reads inventory" on public.inventory_items for select to authenticated
  using (business_id = public.my_business_id());
create policy "Permitted members add inventory" on public.inventory_items for insert to authenticated
  with check (user_id = (select auth.uid()) and public.has_permission(public.my_business_id(), 'items_add'));
create policy "Permitted members edit inventory" on public.inventory_items for update to authenticated
  using (business_id = public.my_business_id() and public.has_permission(business_id, 'items_edit'))
  with check (business_id = public.my_business_id() and public.has_permission(business_id, 'items_edit'));
create policy "Permitted members delete inventory" on public.inventory_items for delete to authenticated
  using (business_id = public.my_business_id() and public.has_permission(business_id, 'items_delete'));

drop policy if exists "Users can read their own sales" on public.sales;
drop policy if exists "Users can add their own sales" on public.sales;
drop policy if exists "Permitted members read sales" on public.sales;
create policy "Permitted members read sales" on public.sales for select to authenticated
  using (business_id = public.my_business_id()
         and (public.has_permission(business_id, 'sales_view') or user_id = (select auth.uid())));
-- Sales can only be created through record_sale (below), which checks permission and stock.
revoke insert, update, delete on public.sales from authenticated;

create or replace function public.record_sale(
  p_item_id uuid, p_quantity integer, p_discount_type text default 'none', p_discount_value numeric default 0
) returns public.sales language plpgsql security definer set search_path = public as $$
declare
  v_bid uuid := public.my_business_id();
  v_item public.inventory_items;
  v_subtotal numeric(12,2);
  v_discount numeric(12,2);
  v_value numeric(12,2) := coalesce(p_discount_value, 0);
  v_sale public.sales;
begin
  if v_bid is null or not public.has_permission(v_bid, 'sales_record') then
    raise exception 'You do not have permission to record sales';
  end if;
  if p_quantity is null or p_quantity < 1 then raise exception 'Quantity must be at least 1'; end if;
  if p_discount_type not in ('none', 'percent', 'amount') then raise exception 'Invalid discount type'; end if;
  if v_value < 0 then raise exception 'Discount cannot be negative'; end if;

  select * into v_item from public.inventory_items where id = p_item_id and business_id = v_bid for update;
  if not found then raise exception 'Item not found'; end if;
  if v_item.quantity < p_quantity then raise exception 'Only % in stock', v_item.quantity; end if;

  v_subtotal := round(v_item.unit_price * p_quantity, 2);
  if p_discount_type = 'percent' then
    if v_value > 100 then raise exception 'Percent discount cannot be above 100'; end if;
    v_discount := round(v_subtotal * v_value / 100, 2);
  elsif p_discount_type = 'amount' then
    if v_value > v_subtotal then raise exception 'Discount is more than the sale total'; end if;
    v_discount := round(v_value, 2);
  else
    v_discount := 0; v_value := 0;
  end if;

  perform set_config('app.in_sale', '1', true);   -- the sale itself is logged; skip a duplicate stock-edit entry
  update public.inventory_items set quantity = quantity - p_quantity where id = p_item_id;
  perform set_config('app.in_sale', '', true);

  insert into public.sales (user_id, business_id, item_id, item_name, quantity, unit_price,
                            discount_type, discount_value, discount_amount, total)
  values (auth.uid(), v_bid, v_item.id, v_item.name, p_quantity, v_item.unit_price,
          p_discount_type, v_value, v_discount, v_subtotal - v_discount)
  returning * into v_sale;
  return v_sale;
end;
$$;

create or replace function public.audit_inventory_item()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_changes jsonb := '{}'::jsonb; v_old jsonb; v_new jsonb; k text;
begin
  if tg_op = 'INSERT' then
    perform public.log_audit(new.business_id, 'item', 'created', new.id, new.name,
      jsonb_build_object('quantity', new.quantity, 'unit_price', new.unit_price));
    return new;
  elsif tg_op = 'DELETE' then
    perform public.log_audit(old.business_id, 'item', 'deleted', old.id, old.name,
      jsonb_build_object('quantity', old.quantity, 'unit_price', old.unit_price));
    return old;
  end if;

  if coalesce(current_setting('app.in_sale', true), '') = '1' then return new; end if;
  v_old := to_jsonb(old); v_new := to_jsonb(new);
  foreach k in array array['name', 'sku', 'category', 'quantity', 'unit_price', 'reorder_level', 'supplier'] loop
    if (v_old -> k) is distinct from (v_new -> k) then
      v_changes := v_changes || jsonb_build_object(k, jsonb_build_object('from', v_old -> k, 'to', v_new -> k));
    end if;
  end loop;
  if v_changes <> '{}'::jsonb then
    perform public.log_audit(new.business_id, 'item', 'updated', new.id, new.name, v_changes);
  end if;
  return new;
end;
$$;
drop trigger if exists inventory_items_audit on public.inventory_items;
create trigger inventory_items_audit after insert or update or delete on public.inventory_items
  for each row execute function public.audit_inventory_item();

create or replace function public.audit_sale()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  perform public.log_audit(new.business_id, 'sale', 'recorded', new.id, new.item_name,
    jsonb_build_object('quantity', new.quantity, 'discount', new.discount_amount, 'total', new.total));
  return new;
end;
$$;
drop trigger if exists sales_audit on public.sales;
create trigger sales_audit after insert on public.sales for each row execute function public.audit_sale();

------------------------------------------------------------------------
-- 4. Suppliers: bank details + audit through the shared log
------------------------------------------------------------------------
alter table public.suppliers add column if not exists bank_name text not null default '';
alter table public.suppliers add column if not exists bank_account_name text not null default '';
alter table public.suppliers add column if not exists bank_account_number text not null default '';
-- These are stored details only. There is no payment, settlement or transfer feature.

create or replace function public.audit_supplier()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_action text; v_changes jsonb := '{}'::jsonb; v_old jsonb; v_new jsonb; k text;
begin
  if tg_op = 'INSERT' then
    v_action := 'created';
  else
    v_old := to_jsonb(old); v_new := to_jsonb(new);
    for k in select jsonb_object_keys(v_new) loop
      if k not in ('updated_at', 'updated_by', 'archived_by') and (v_old -> k) is distinct from (v_new -> k) then
        if k like 'bank_%' then   -- never copy bank details into the log, only the fact they changed
          v_changes := v_changes || jsonb_build_object(k, jsonb_build_object('changed', true));
        else
          v_changes := v_changes || jsonb_build_object(k, jsonb_build_object('from', v_old -> k, 'to', v_new -> k));
        end if;
      end if;
    end loop;
    if v_changes = '{}'::jsonb then return new; end if;

    if old.archived_at is null and new.archived_at is not null then v_action := 'archived';
    elsif old.archived_at is not null and new.archived_at is null then v_action := 'restored';
    elsif old.status <> new.status and new.status = 'inactive' then v_action := 'deactivated';
    elsif old.status <> new.status and new.status = 'active' then v_action := 'activated';
    else v_action := 'updated';
    end if;
  end if;
  perform public.log_audit(new.business_id, 'supplier', v_action, new.id, new.name, v_changes);
  return new;
end;
$$;

-- Open orders (including those waiting for approval) block archiving a supplier.
create or replace function public.suppliers_before_write()
returns trigger language plpgsql security invoker set search_path = public as $$
begin
  new.name := trim(new.name);
  new.phone := trim(new.phone);
  if tg_op = 'INSERT' then
    new.created_by := auth.uid(); new.updated_by := auth.uid();
    new.archived_at := null; new.archived_by := null;
  else
    new.business_id := old.business_id; new.created_by := old.created_by; new.created_at := old.created_at;
    new.updated_by := auth.uid(); new.updated_at := now();
    if new.archived_at is not null and old.archived_at is null then
      if exists (select 1 from public.purchase_orders po
                 where po.supplier_id = old.id and po.status in ('draft', 'pending_approval', 'approved', 'ordered')) then
        raise exception 'Cancel or complete this supplier''s open purchase orders before archiving';
      end if;
      new.status := 'inactive'; new.archived_by := auth.uid();
    elsif new.archived_at is null then
      new.archived_by := null;
    else
      new.archived_at := old.archived_at; new.archived_by := old.archived_by;
    end if;
  end if;
  return new;
end;
$$;

------------------------------------------------------------------------
-- 5. Purchase limit and approval workflow
------------------------------------------------------------------------
create table if not exists public.business_settings (
  business_id uuid primary key references public.businesses(id) on delete cascade,
  purchase_approval_limit numeric(14,2) check (purchase_approval_limit >= 0),
  updated_by uuid references auth.users(id) on delete set null,
  updated_at timestamptz not null default now()
);
alter table public.business_settings enable row level security;
drop policy if exists "Managers read settings" on public.business_settings;
create policy "Managers read settings" on public.business_settings for select to authenticated
  using (public.is_business_manager(business_id));
revoke all on public.business_settings from anon;
revoke insert, update, delete on public.business_settings from authenticated;

-- Only the owner can set the limit. Leave it empty to turn approvals off.
create or replace function public.set_purchase_limit(p_limit numeric)
returns void language plpgsql security definer set search_path = public as $$
declare v_bid uuid := public.my_business_id(); v_old numeric;
begin
  if v_bid is null or not public.is_business_owner(v_bid) then raise exception 'Only the business owner can set the purchase limit'; end if;
  if p_limit is not null and p_limit < 0 then raise exception 'The limit cannot be negative'; end if;
  select purchase_approval_limit into v_old from public.business_settings where business_id = v_bid;
  insert into public.business_settings (business_id, purchase_approval_limit, updated_by, updated_at)
  values (v_bid, p_limit, auth.uid(), now())
  on conflict (business_id) do update set purchase_approval_limit = excluded.purchase_approval_limit,
    updated_by = auth.uid(), updated_at = now();
  perform public.log_audit(v_bid, 'settings', 'limit_changed', v_bid, 'Purchase approval limit',
    jsonb_build_object('limit', jsonb_build_object('from', v_old, 'to', p_limit)));
end;
$$;

alter table public.purchase_orders drop constraint if exists purchase_orders_status_check;
alter table public.purchase_orders add constraint purchase_orders_status_check
  check (status in ('draft', 'pending_approval', 'approved', 'rejected', 'ordered', 'received', 'cancelled'));
alter table public.purchase_orders add column if not exists total_estimate numeric(14,2) not null default 0;
alter table public.purchase_orders add column if not exists requires_approval boolean not null default false;
alter table public.purchase_orders add column if not exists reviewed_by uuid references auth.users(id) on delete set null;
alter table public.purchase_orders add column if not exists reviewed_at timestamptz;
alter table public.purchase_orders add column if not exists decision_note text not null default '';
alter table public.purchase_orders add column if not exists edited_by_owner boolean not null default false;

update public.purchase_orders po set total_estimate = coalesce(
  (select sum(l.quantity * l.unit_cost) from public.purchase_order_lines l where l.purchase_order_id = po.id), 0);

-- Purchase orders are created and reviewed only through the functions below.
revoke insert, update on public.purchase_orders from authenticated;
grant update (status, notes, expected_date) on public.purchase_orders to authenticated;
revoke insert, update, delete on public.purchase_order_lines from authenticated;

create or replace function public.purchase_orders_guard()
returns trigger language plpgsql security invoker set search_path = public as $$
declare v_review boolean := coalesce(current_setting('app.po_review', true), '') = '1';
begin
  new.business_id := old.business_id; new.po_number := old.po_number; new.supplier_id := old.supplier_id;
  new.supplier_name := old.supplier_name; new.supplier_contact_person := old.supplier_contact_person;
  new.supplier_phone := old.supplier_phone; new.supplier_email := old.supplier_email;
  new.supplier_address := old.supplier_address; new.created_by := old.created_by; new.created_at := old.created_at;
  new.requires_approval := old.requires_approval;
  if not v_review then
    new.total_estimate := old.total_estimate; new.reviewed_by := old.reviewed_by; new.reviewed_at := old.reviewed_at;
    new.decision_note := old.decision_note; new.edited_by_owner := old.edited_by_owner;
    if new.status <> old.status and not (
         (old.status = 'draft' and new.status in ('ordered', 'cancelled'))
      or (old.status = 'approved' and new.status in ('ordered', 'cancelled'))
      or (old.status = 'pending_approval' and new.status = 'cancelled')
      or (old.status = 'ordered' and new.status in ('received', 'cancelled'))) then
      raise exception 'A purchase order cannot move from % to %', old.status, new.status;
    end if;
  end if;
  return new;
end;
$$;

create or replace function public.insert_po_lines(p_po_id uuid, p_business_id uuid, p_lines jsonb)
returns numeric language plpgsql security definer set search_path = public as $$
declare v_line jsonb; v_item uuid; v_name text; v_qty integer; v_cost numeric; v_total numeric := 0;
begin
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception 'Add at least one item to the purchase order';
  end if;
  for v_line in select * from jsonb_array_elements(p_lines) loop
    v_item := nullif(v_line ->> 'item_id', '')::uuid;
    v_name := trim(coalesce(v_line ->> 'item_name', ''));
    v_qty := (v_line ->> 'quantity')::integer;
    v_cost := coalesce(nullif(v_line ->> 'unit_cost', '')::numeric, 0);
    if v_item is not null then
      select name into v_name from public.inventory_items where id = v_item and business_id = p_business_id;
      if not found then raise exception 'Inventory item not found'; end if;
    end if;
    if v_name = '' then raise exception 'Every line needs an item name'; end if;
    if v_qty is null or v_qty < 1 then raise exception 'Quantities must be 1 or more'; end if;
    if v_cost < 0 then raise exception 'Costs cannot be negative'; end if;
    insert into public.purchase_order_lines (purchase_order_id, item_id, item_name, quantity, unit_cost)
    values (p_po_id, v_item, v_name, v_qty, v_cost);
    v_total := v_total + v_qty * v_cost;
  end loop;
  return v_total;
end;
$$;
revoke all on function public.insert_po_lines(uuid, uuid, jsonb) from public, anon, authenticated;

drop function if exists public.create_purchase_order(uuid, text, date, jsonb, boolean);
-- A manager's order above the owner's limit is held as "pending_approval" automatically.
create or replace function public.create_purchase_order(
  p_supplier_id uuid, p_notes text, p_expected_date date, p_lines jsonb, p_allow_inactive boolean default false
) returns public.purchase_orders language plpgsql security definer set search_path = public as $$
declare
  v_bid uuid := public.my_business_id();
  v_role text;
  v_sup public.suppliers;
  v_po public.purchase_orders;
  v_total numeric;
  v_limit numeric;
  v_pending boolean;
begin
  if v_bid is null or not public.is_business_manager(v_bid) then
    raise exception 'Only the owner or managers can create purchase orders';
  end if;
  select m.role into v_role from public.business_members m where m.user_id = auth.uid();

  select * into v_sup from public.suppliers where id = p_supplier_id and business_id = v_bid;
  if not found then raise exception 'Supplier not found'; end if;
  if v_sup.archived_at is not null then raise exception 'This supplier is archived'; end if;
  if v_sup.status <> 'active' and not coalesce(p_allow_inactive, false) then
    raise exception 'This supplier is inactive. Reactivate it or choose another supplier';
  end if;
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception 'Add at least one item to the purchase order';
  end if;

  select coalesce(sum((e ->> 'quantity')::integer * coalesce(nullif(e ->> 'unit_cost', '')::numeric, 0)), 0)
    into v_total from jsonb_array_elements(p_lines) e;
  select purchase_approval_limit into v_limit from public.business_settings where business_id = v_bid;
  v_pending := v_role <> 'owner' and v_limit is not null and v_total > v_limit;

  insert into public.purchase_orders (
    business_id, supplier_id, supplier_name, supplier_contact_person, supplier_phone, supplier_email,
    supplier_address, expected_date, notes, total_estimate, requires_approval, status
  ) values (
    v_bid, v_sup.id, v_sup.name, v_sup.contact_person, v_sup.phone, v_sup.email,
    concat_ws(', ', nullif(v_sup.address, ''), nullif(v_sup.city, ''), nullif(v_sup.state, ''), nullif(v_sup.country, '')),
    p_expected_date, coalesce(trim(p_notes), ''), v_total, v_pending,
    case when v_pending then 'pending_approval' else 'draft' end
  ) returning * into v_po;

  perform public.insert_po_lines(v_po.id, v_bid, p_lines);
  return v_po;
end;
$$;

-- Owner only: edit a waiting request, then approve it, reject it, or just save the edits.
create or replace function public.review_purchase_order(
  p_po_id uuid, p_decision text, p_lines jsonb default null, p_notes text default null,
  p_expected_date date default null, p_note text default ''
) returns public.purchase_orders language plpgsql security definer set search_path = public as $$
declare v_bid uuid := public.my_business_id(); v_po public.purchase_orders; v_total numeric;
begin
  if v_bid is null or not public.is_business_owner(v_bid) then
    raise exception 'Only the business owner can review purchase orders';
  end if;
  if p_decision not in ('approve', 'reject', 'save') then raise exception 'Invalid decision'; end if;

  select * into v_po from public.purchase_orders where id = p_po_id and business_id = v_bid for update;
  if not found then raise exception 'Purchase order not found'; end if;
  if v_po.status <> 'pending_approval' then raise exception 'This purchase order is not waiting for approval'; end if;

  perform set_config('app.po_review', '1', true);
  if p_lines is not null then
    delete from public.purchase_order_lines where purchase_order_id = v_po.id;
    v_total := public.insert_po_lines(v_po.id, v_bid, p_lines);
  else
    v_total := v_po.total_estimate;
  end if;

  update public.purchase_orders set
    total_estimate = v_total,
    notes = coalesce(p_notes, notes),
    expected_date = coalesce(p_expected_date, expected_date),
    status = case p_decision when 'approve' then 'approved' when 'reject' then 'rejected' else 'pending_approval' end,
    edited_by_owner = edited_by_owner or p_lines is not null,
    reviewed_by = case when p_decision = 'save' then reviewed_by else auth.uid() end,
    reviewed_at = case when p_decision = 'save' then reviewed_at else now() end,
    decision_note = coalesce(nullif(trim(p_note), ''), decision_note)
  where id = v_po.id returning * into v_po;
  perform set_config('app.po_review', '', true);

  if p_decision = 'save' then
    perform public.log_audit(v_bid, 'purchase_order', 'updated', v_po.id, v_po.po_number,
      jsonb_build_object('total', v_total, 'edited_by_owner', true));
  end if;
  return v_po;
end;
$$;

create or replace function public.audit_purchase_order()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    perform public.log_audit(new.business_id, 'purchase_order', 'created', new.id, new.po_number,
      jsonb_build_object('supplier', new.supplier_name, 'total', new.total_estimate, 'status', new.status));
  elsif new.status <> old.status then
    perform public.log_audit(new.business_id, 'purchase_order',
      case new.status when 'approved' then 'approved' when 'rejected' then 'rejected' else 'status_changed' end,
      new.id, new.po_number,
      jsonb_build_object('status', jsonb_build_object('from', old.status, 'to', new.status),
                         'total', new.total_estimate, 'edited_by_owner', new.edited_by_owner));
  end if;
  return new;
end;
$$;
drop trigger if exists purchase_orders_audit on public.purchase_orders;
create trigger purchase_orders_audit after insert or update on public.purchase_orders
  for each row execute function public.audit_purchase_order();

------------------------------------------------------------------------
-- 6. Team management
------------------------------------------------------------------------
drop function if exists public.add_employee(text);

create or replace function public.ensure_my_business()
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid(); v_bid uuid; v_role text; v_perms text[] := '{}'; v_email text; v_inv public.team_invites;
begin
  if v_uid is null then raise exception 'Not signed in'; end if;
  perform pg_advisory_xact_lock(hashtext(v_uid::text));

  select m.business_id, m.role, m.permissions into v_bid, v_role, v_perms
  from public.business_members m where m.user_id = v_uid;

  if v_bid is null then
    select email into v_email from auth.users where id = v_uid;
    select * into v_inv from public.team_invites i where i.email = lower(coalesce(v_email, '')) limit 1;
    if found then
      insert into public.business_members (business_id, user_id, role, permissions)
      values (v_inv.business_id, v_uid, v_inv.role, v_inv.permissions);
      delete from public.team_invites where business_id = v_inv.business_id and email = v_inv.email;
      v_bid := v_inv.business_id; v_role := v_inv.role; v_perms := v_inv.permissions;
    else
      insert into public.businesses (name, created_by)
      values (coalesce(nullif(split_part(v_email, '@', 1), ''), 'My') || '''s business', v_uid)
      returning id into v_bid;
      insert into public.business_members (business_id, user_id, role) values (v_bid, v_uid, 'owner');
      v_role := 'owner'; v_perms := '{}';
    end if;
  end if;
  return jsonb_build_object('business_id', v_bid, 'role', v_role, 'permissions', to_jsonb(coalesce(v_perms, '{}')));
end;
$$;

create or replace function public.list_team()
returns table (member_id uuid, member_email text, member_role text, member_permissions text[], is_pending boolean, joined_at timestamptz)
language plpgsql security definer set search_path = public as $$
declare v_bid uuid := public.my_business_id();
begin
  if v_bid is null or not public.is_business_manager(v_bid) then raise exception 'Only the owner or managers can view the team'; end if;
  return query
    select m.user_id, u.email::text, m.role, m.permissions, false, m.created_at
      from public.business_members m join auth.users u on u.id = m.user_id where m.business_id = v_bid
    union all
    select null::uuid, i.email, i.role, i.permissions, true, i.created_at
      from public.team_invites i where i.business_id = v_bid;
end;
$$;

-- Owner adds managers or employees; managers add employees only. If the person has no account yet,
-- an invitation is saved and applied automatically when they sign up with that email.
create or replace function public.add_team_member(p_email text, p_role text, p_permissions text[] default '{}')
returns text language plpgsql security definer set search_path = public as $$
declare
  v_bid uuid := public.my_business_id(); v_my_role text; v_email text := lower(trim(coalesce(p_email, '')));
  v_perms text[] := coalesce(p_permissions, '{}'); v_target uuid; v_old uuid; v_outcome text;
begin
  select m.role into v_my_role from public.business_members m where m.user_id = auth.uid();
  if v_bid is null or v_my_role not in ('owner', 'manager') then raise exception 'Only the owner or managers can add team members'; end if;
  if p_role not in ('manager', 'employee') then raise exception 'Choose manager or employee'; end if;
  if p_role = 'manager' and v_my_role <> 'owner' then raise exception 'Only the business owner can add managers'; end if;
  if v_email !~ '^\S+@\S+\.\S+$' then raise exception 'Enter a valid email address'; end if;
  if p_role = 'manager' then v_perms := '{}'; end if;
  if not (v_perms <@ array['items_add', 'items_edit', 'items_delete', 'sales_record', 'sales_view']::text[]) then
    raise exception 'Unknown permission';
  end if;

  select id into v_target from auth.users where lower(email) = v_email;
  if v_target is null then
    insert into public.team_invites (business_id, email, role, permissions, invited_by)
    values (v_bid, v_email, p_role, v_perms, auth.uid())
    on conflict (business_id, email) do update set role = excluded.role, permissions = excluded.permissions;
    v_outcome := 'invited';
  else
    select m.business_id into v_old from public.business_members m where m.user_id = v_target;
    if v_old = v_bid then raise exception 'That person is already on your team'; end if;
    if v_old is not null then
      -- Only an empty business that was created automatically on their first sign-in can be left behind.
      if (select count(*) from public.business_members where business_id = v_old) > 1
         or exists (select 1 from public.suppliers where business_id = v_old)
         or exists (select 1 from public.purchase_orders where business_id = v_old)
         or exists (select 1 from public.inventory_items where business_id = v_old)
         or exists (select 1 from public.sales where business_id = v_old) then
        raise exception 'That person already runs a business with data of its own';
      end if;
      delete from public.businesses where id = v_old;
    end if;
    insert into public.business_members (business_id, user_id, role, permissions) values (v_bid, v_target, p_role, v_perms);
    v_outcome := 'added';
  end if;
  perform public.log_audit(v_bid, 'team', v_outcome, v_target, v_email,
    jsonb_build_object('role', p_role, 'permissions', to_jsonb(v_perms)));
  return v_outcome;
end;
$$;

create or replace function public.cancel_invite(p_email text)
returns void language plpgsql security definer set search_path = public as $$
declare v_bid uuid := public.my_business_id();
begin
  if v_bid is null or not public.is_business_manager(v_bid) then raise exception 'Only the owner or managers can cancel invitations'; end if;
  delete from public.team_invites where business_id = v_bid and email = lower(trim(p_email));
end;
$$;

-- Owner only: promote an employee to manager or return a manager to employee.
create or replace function public.set_member_role(p_user_id uuid, p_role text)
returns void language plpgsql security definer set search_path = public as $$
declare v_bid uuid := public.my_business_id(); v_old text; v_email text;
begin
  if v_bid is null or not public.is_business_owner(v_bid) then raise exception 'Only the business owner can change roles'; end if;
  if p_role not in ('manager', 'employee') then raise exception 'Choose manager or employee'; end if;
  select m.role into v_old from public.business_members m where m.user_id = p_user_id and m.business_id = v_bid;
  if v_old is null then raise exception 'That person is not on your team'; end if;
  if v_old = 'owner' then raise exception 'The owner''s role cannot be changed'; end if;
  update public.business_members set role = p_role, permissions = '{}' where user_id = p_user_id and business_id = v_bid;
  select email into v_email from auth.users where id = p_user_id;
  perform public.log_audit(v_bid, 'team', 'role_changed', p_user_id, v_email,
    jsonb_build_object('role', jsonb_build_object('from', v_old, 'to', p_role)));
end;
$$;

-- Owner or manager: choose the special permissions an employee has.
create or replace function public.set_member_permissions(p_user_id uuid, p_permissions text[])
returns void language plpgsql security definer set search_path = public as $$
declare v_bid uuid := public.my_business_id(); v_role text; v_old text[]; v_new text[] := coalesce(p_permissions, '{}'); v_email text;
begin
  if v_bid is null or not public.is_business_manager(v_bid) then raise exception 'Only the owner or managers can change permissions'; end if;
  select m.role, m.permissions into v_role, v_old from public.business_members m where m.user_id = p_user_id and m.business_id = v_bid;
  if v_role is null then raise exception 'That person is not on your team'; end if;
  if v_role <> 'employee' then raise exception 'Permissions apply to employees only'; end if;
  if not (v_new <@ array['items_add', 'items_edit', 'items_delete', 'sales_record', 'sales_view']::text[]) then raise exception 'Unknown permission'; end if;
  update public.business_members set permissions = v_new where user_id = p_user_id and business_id = v_bid;
  select email into v_email from auth.users where id = p_user_id;
  perform public.log_audit(v_bid, 'team', 'permissions_changed', p_user_id, v_email,
    jsonb_build_object('permissions', jsonb_build_object('from', to_jsonb(v_old), 'to', to_jsonb(v_new))));
end;
$$;

create or replace function public.remove_team_member(p_user_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v_bid uuid := public.my_business_id(); v_my_role text; v_role text; v_email text;
begin
  select m.role into v_my_role from public.business_members m where m.user_id = auth.uid();
  if v_bid is null or v_my_role not in ('owner', 'manager') then raise exception 'Only the owner or managers can remove team members'; end if;
  if p_user_id = auth.uid() then raise exception 'You cannot remove yourself'; end if;
  select m.role into v_role from public.business_members m where m.user_id = p_user_id and m.business_id = v_bid;
  if v_role is null then raise exception 'That person is not on your team'; end if;
  if v_role = 'owner' then raise exception 'The owner cannot be removed'; end if;
  if v_role = 'manager' and v_my_role <> 'owner' then raise exception 'Only the business owner can remove managers'; end if;
  delete from public.business_members where user_id = p_user_id and business_id = v_bid;
  select email into v_email from auth.users where id = p_user_id;
  perform public.log_audit(v_bid, 'team', 'removed', p_user_id, v_email, jsonb_build_object('role', v_role));
end;
$$;

------------------------------------------------------------------------
-- 7. Function permissions
------------------------------------------------------------------------
do $$
declare f text;
begin
  foreach f in array array[
    'public.my_business_id()', 'public.is_business_manager(uuid)', 'public.is_business_owner(uuid)',
    'public.has_permission(uuid, text)', 'public.record_sale(uuid, integer, text, numeric)',
    'public.set_purchase_limit(numeric)',
    'public.create_purchase_order(uuid, text, date, jsonb, boolean)',
    'public.review_purchase_order(uuid, text, jsonb, text, date, text)',
    'public.ensure_my_business()', 'public.list_team()',
    'public.add_team_member(text, text, text[])', 'public.cancel_invite(text)',
    'public.set_member_role(uuid, text)', 'public.set_member_permissions(uuid, text[])',
    'public.remove_team_member(uuid)'
  ] loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $$;
