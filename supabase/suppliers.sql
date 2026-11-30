-- Gratitude Technologies Inventory: Supplier Management
-- Run once in Supabase Dashboard > SQL Editor (after schema.sql and sales.sql).
--
-- Adds: businesses + manager/employee roles, suppliers, purchase orders,
-- and an audit log for supplier changes. Every table uses Row Level Security,
-- and ONLY managers of a business can read or change its supplier data.
-- No supplier payment, settlement or bank-transfer tracking is included.

------------------------------------------------------------------------
-- 1. Businesses and roles
------------------------------------------------------------------------
create table if not exists public.businesses (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  created_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now()
);

create table if not exists public.business_members (
  business_id uuid not null references public.businesses(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  role text not null check (role in ('manager', 'employee')),
  created_at timestamptz not null default now(),
  primary key (business_id, user_id)
);

-- A person belongs to exactly one business.
create unique index if not exists business_members_one_business_per_user
  on public.business_members(user_id);

alter table public.businesses enable row level security;
alter table public.business_members enable row level security;

-- Security-definer helper: avoids recursive RLS and cannot be spoofed by the client.
create or replace function public.is_business_manager(p_business_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.business_members m
    where m.business_id = p_business_id
      and m.user_id = auth.uid()
      and m.role = 'manager'
  );
$$;

drop policy if exists "Members can read their business" on public.businesses;
create policy "Members can read their business"
  on public.businesses for select to authenticated
  using (exists (
    select 1 from public.business_members m
    where m.business_id = businesses.id and m.user_id = (select auth.uid())
  ));

drop policy if exists "Members can read their membership" on public.business_members;
create policy "Members can read their membership"
  on public.business_members for select to authenticated
  using (user_id = (select auth.uid()) or public.is_business_manager(business_id));
-- No insert/update/delete policies: membership only changes through the functions below.

-- First sign-in creates a business and makes the person its manager.
create or replace function public.ensure_my_business()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_bid uuid;
  v_role text;
  v_email text;
begin
  if v_uid is null then raise exception 'Not signed in'; end if;
  perform pg_advisory_xact_lock(hashtext(v_uid::text));

  select m.business_id, m.role into v_bid, v_role
  from public.business_members m where m.user_id = v_uid;

  if v_bid is null then
    select email into v_email from auth.users where id = v_uid;
    insert into public.businesses (name, created_by)
    values (coalesce(nullif(split_part(v_email, '@', 1), ''), 'My') || '''s business', v_uid)
    returning id into v_bid;
    insert into public.business_members (business_id, user_id, role)
    values (v_bid, v_uid, 'manager');
    v_role := 'manager';
  end if;

  return jsonb_build_object('business_id', v_bid, 'role', v_role);
end;
$$;

-- Managers add an existing account (by email) to their business as an employee.
-- Employees get NO supplier access, whatever other permissions they may have.
create or replace function public.add_employee(p_email text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_bid uuid;
  v_target uuid;
  v_old uuid;
begin
  select m.business_id into v_bid
  from public.business_members m where m.user_id = auth.uid() and m.role = 'manager';
  if v_bid is null then raise exception 'Only managers can add employees'; end if;

  select id into v_target from auth.users where lower(email) = lower(trim(p_email));
  if v_target is null then
    raise exception 'No account with that email. Ask them to sign up first.';
  end if;

  select m.business_id into v_old from public.business_members m where m.user_id = v_target;
  if v_old = v_bid then return; end if;

  if v_old is not null then
    -- Only move someone out of an empty, single-person business created automatically on sign-in.
    if (select count(*) from public.business_members where business_id = v_old) > 1
       or exists (select 1 from public.suppliers where business_id = v_old)
       or exists (select 1 from public.purchase_orders where business_id = v_old) then
      raise exception 'That person already belongs to another business';
    end if;
    delete from public.businesses where id = v_old;
  end if;

  insert into public.business_members (business_id, user_id, role)
  values (v_bid, v_target, 'employee');
end;
$$;

------------------------------------------------------------------------
-- 2. Suppliers (managers only)
------------------------------------------------------------------------
create table if not exists public.suppliers (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references public.businesses(id) on delete cascade,
  name text not null check (length(trim(name)) > 0),
  contact_person text not null default '',
  phone text not null check (length(trim(phone)) > 0),
  alt_phone text not null default '',
  email text not null default '',
  address text not null default '',
  city text not null default '',
  state text not null default '',
  country text not null default '',
  website text not null default '',
  notes text not null default '',
  status text not null default 'active' check (status in ('active', 'inactive')),
  archived_at timestamptz,
  archived_by uuid references auth.users(id) on delete set null,
  created_by uuid references auth.users(id) on delete set null,
  updated_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create unique index if not exists suppliers_unique_name
  on public.suppliers (business_id, lower(name)) where archived_at is null;
create index if not exists suppliers_business_idx on public.suppliers (business_id, status);

alter table public.suppliers enable row level security;

drop policy if exists "Managers read suppliers" on public.suppliers;
create policy "Managers read suppliers"
  on public.suppliers for select to authenticated
  using (public.is_business_manager(business_id));

drop policy if exists "Managers add suppliers" on public.suppliers;
create policy "Managers add suppliers"
  on public.suppliers for insert to authenticated
  with check (public.is_business_manager(business_id));

drop policy if exists "Managers update suppliers" on public.suppliers;
create policy "Managers update suppliers"
  on public.suppliers for update to authenticated
  using (public.is_business_manager(business_id))
  with check (public.is_business_manager(business_id));
-- No delete policy: suppliers are archived, never deleted, so purchase order history stays intact.

revoke all on public.suppliers from anon;
revoke delete on public.suppliers from authenticated;

create or replace function public.suppliers_before_write()
returns trigger
language plpgsql
security invoker
set search_path = public
as $$
begin
  new.name := trim(new.name);
  new.phone := trim(new.phone);

  if tg_op = 'INSERT' then
    new.created_by := auth.uid();
    new.updated_by := auth.uid();
    new.archived_at := null;
    new.archived_by := null;
  else
    -- A supplier can never be moved to another business or have its origin rewritten.
    new.business_id := old.business_id;
    new.created_by := old.created_by;
    new.created_at := old.created_at;
    new.updated_by := auth.uid();
    new.updated_at := now();

    if new.archived_at is not null and old.archived_at is null then
      if exists (select 1 from public.purchase_orders po
                 where po.supplier_id = old.id and po.status in ('draft', 'ordered')) then
        raise exception 'Cancel or complete this supplier''s open purchase orders before archiving';
      end if;
      new.status := 'inactive';
      new.archived_by := auth.uid();
    elsif new.archived_at is null then
      new.archived_by := null;
    else
      new.archived_at := old.archived_at;
      new.archived_by := old.archived_by;
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists suppliers_before_write on public.suppliers;
create trigger suppliers_before_write
  before insert or update on public.suppliers
  for each row execute function public.suppliers_before_write();

------------------------------------------------------------------------
-- 3. Supplier audit log (written by trigger only, readable by managers)
------------------------------------------------------------------------
create table if not exists public.supplier_audit_log (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references public.businesses(id) on delete cascade,
  supplier_id uuid references public.suppliers(id) on delete set null,
  supplier_name text not null,
  action text not null check (action in ('created', 'updated', 'activated', 'deactivated', 'archived', 'restored')),
  changes jsonb not null default '{}'::jsonb,
  actor_id uuid,
  actor_email text,
  created_at timestamptz not null default now()
);

create index if not exists supplier_audit_business_idx
  on public.supplier_audit_log (business_id, created_at desc);
create index if not exists supplier_audit_supplier_idx
  on public.supplier_audit_log (supplier_id, created_at desc);

alter table public.supplier_audit_log enable row level security;

drop policy if exists "Managers read supplier audit" on public.supplier_audit_log;
create policy "Managers read supplier audit"
  on public.supplier_audit_log for select to authenticated
  using (public.is_business_manager(business_id));
-- No insert/update/delete policies: the log cannot be edited or erased from the app.

revoke all on public.supplier_audit_log from anon;
revoke insert, update, delete on public.supplier_audit_log from authenticated;

create or replace function public.audit_supplier()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_action text;
  v_changes jsonb := '{}'::jsonb;
  v_email text;
  v_old jsonb;
  v_new jsonb;
  k text;
begin
  select email into v_email from auth.users where id = auth.uid();

  if tg_op = 'INSERT' then
    v_action := 'created';
  else
    v_old := to_jsonb(old);
    v_new := to_jsonb(new);
    for k in select jsonb_object_keys(v_new) loop
      if k not in ('updated_at', 'updated_by', 'archived_by')
         and (v_old -> k) is distinct from (v_new -> k) then
        v_changes := v_changes || jsonb_build_object(k, jsonb_build_object('from', v_old -> k, 'to', v_new -> k));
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

  insert into public.supplier_audit_log (business_id, supplier_id, supplier_name, action, changes, actor_id, actor_email)
  values (new.business_id, new.id, new.name, v_action, v_changes, auth.uid(), v_email);
  return new;
end;
$$;

drop trigger if exists suppliers_audit on public.suppliers;
create trigger suppliers_audit
  after insert or update on public.suppliers
  for each row execute function public.audit_supplier();

------------------------------------------------------------------------
-- 4. Purchase orders (managers only) linked to the supplier directory
------------------------------------------------------------------------
create sequence if not exists public.purchase_order_seq;
grant usage on sequence public.purchase_order_seq to authenticated;

create table if not exists public.purchase_orders (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references public.businesses(id) on delete cascade,
  po_number text not null unique default ('PO-' || lpad(nextval('public.purchase_order_seq')::text, 5, '0')),
  supplier_id uuid not null references public.suppliers(id) on delete restrict,
  -- Snapshot of the supplier at the time of ordering, so history never changes.
  supplier_name text not null,
  supplier_contact_person text not null default '',
  supplier_phone text not null default '',
  supplier_email text not null default '',
  supplier_address text not null default '',
  status text not null default 'draft' check (status in ('draft', 'ordered', 'received', 'cancelled')),
  expected_date date,
  notes text not null default '',
  created_by uuid default auth.uid() references auth.users(id) on delete set null,
  created_at timestamptz not null default now()
);

create table if not exists public.purchase_order_lines (
  id uuid primary key default gen_random_uuid(),
  purchase_order_id uuid not null references public.purchase_orders(id) on delete cascade,
  item_id uuid references public.inventory_items(id) on delete set null,
  item_name text not null check (length(trim(item_name)) > 0),
  quantity integer not null check (quantity > 0),
  unit_cost numeric(12, 2) not null default 0 check (unit_cost >= 0)
);

create index if not exists purchase_orders_business_idx on public.purchase_orders (business_id, created_at desc);
create index if not exists purchase_orders_supplier_idx on public.purchase_orders (supplier_id);
create index if not exists po_lines_order_idx on public.purchase_order_lines (purchase_order_id);

alter table public.purchase_orders enable row level security;
alter table public.purchase_order_lines enable row level security;

drop policy if exists "Managers read purchase orders" on public.purchase_orders;
create policy "Managers read purchase orders"
  on public.purchase_orders for select to authenticated
  using (public.is_business_manager(business_id));

drop policy if exists "Managers add purchase orders" on public.purchase_orders;
create policy "Managers add purchase orders"
  on public.purchase_orders for insert to authenticated
  with check (public.is_business_manager(business_id));

drop policy if exists "Managers update purchase orders" on public.purchase_orders;
create policy "Managers update purchase orders"
  on public.purchase_orders for update to authenticated
  using (public.is_business_manager(business_id))
  with check (public.is_business_manager(business_id));

drop policy if exists "Managers read order lines" on public.purchase_order_lines;
create policy "Managers read order lines"
  on public.purchase_order_lines for select to authenticated
  using (exists (select 1 from public.purchase_orders po
                 where po.id = purchase_order_id and public.is_business_manager(po.business_id)));

drop policy if exists "Managers add order lines" on public.purchase_order_lines;
create policy "Managers add order lines"
  on public.purchase_order_lines for insert to authenticated
  with check (exists (select 1 from public.purchase_orders po
                      where po.id = purchase_order_id and public.is_business_manager(po.business_id)));

revoke all on public.purchase_orders, public.purchase_order_lines from anon;
revoke delete on public.purchase_orders, public.purchase_order_lines from authenticated;
revoke update on public.purchase_order_lines from authenticated;

-- Only the status and notes of a purchase order can change; the supplier and its snapshot are locked.
create or replace function public.purchase_orders_guard()
returns trigger
language plpgsql
security invoker
set search_path = public
as $$
begin
  new.business_id := old.business_id;
  new.po_number := old.po_number;
  new.supplier_id := old.supplier_id;
  new.supplier_name := old.supplier_name;
  new.supplier_contact_person := old.supplier_contact_person;
  new.supplier_phone := old.supplier_phone;
  new.supplier_email := old.supplier_email;
  new.supplier_address := old.supplier_address;
  new.created_by := old.created_by;
  new.created_at := old.created_at;
  if old.status in ('received', 'cancelled') and new.status <> old.status then
    raise exception 'A % purchase order cannot be changed', old.status;
  end if;
  return new;
end;
$$;

drop trigger if exists purchase_orders_guard on public.purchase_orders;
create trigger purchase_orders_guard
  before update on public.purchase_orders
  for each row execute function public.purchase_orders_guard();

-- Creates a purchase order from a directory supplier. Contact details are copied from the
-- directory, so managers never retype them. Runs as the caller, so row-level security applies.
create or replace function public.create_purchase_order(
  p_supplier_id uuid,
  p_notes text,
  p_expected_date date,
  p_lines jsonb,
  p_allow_inactive boolean default false
)
returns public.purchase_orders
language plpgsql
security invoker
set search_path = public
as $$
declare
  v_sup public.suppliers;
  v_po public.purchase_orders;
  v_line jsonb;
  v_item_id uuid;
  v_name text;
  v_qty integer;
  v_cost numeric;
begin
  select * into v_sup from public.suppliers where id = p_supplier_id;
  if not found then raise exception 'Supplier not found'; end if;
  if v_sup.archived_at is not null then raise exception 'This supplier is archived'; end if;
  if v_sup.status <> 'active' and not coalesce(p_allow_inactive, false) then
    raise exception 'This supplier is inactive. Reactivate it or choose another supplier';
  end if;
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception 'Add at least one item to the purchase order';
  end if;

  insert into public.purchase_orders (
    business_id, supplier_id, supplier_name, supplier_contact_person,
    supplier_phone, supplier_email, supplier_address, expected_date, notes
  ) values (
    v_sup.business_id, v_sup.id, v_sup.name, v_sup.contact_person,
    v_sup.phone, v_sup.email,
    concat_ws(', ', nullif(v_sup.address, ''), nullif(v_sup.city, ''), nullif(v_sup.state, ''), nullif(v_sup.country, '')),
    p_expected_date, coalesce(trim(p_notes), '')
  ) returning * into v_po;

  for v_line in select * from jsonb_array_elements(p_lines) loop
    v_item_id := nullif(v_line ->> 'item_id', '')::uuid;
    v_name := trim(coalesce(v_line ->> 'item_name', ''));
    v_qty := (v_line ->> 'quantity')::integer;
    v_cost := coalesce(nullif(v_line ->> 'unit_cost', '')::numeric, 0);

    if v_item_id is not null then
      select name into v_name from public.inventory_items where id = v_item_id;
      if not found then raise exception 'Inventory item not found'; end if;
    end if;
    if v_name = '' then raise exception 'Every line needs an item name'; end if;
    if v_qty is null or v_qty < 1 then raise exception 'Quantities must be 1 or more'; end if;
    if v_cost < 0 then raise exception 'Costs cannot be negative'; end if;

    insert into public.purchase_order_lines (purchase_order_id, item_id, item_name, quantity, unit_cost)
    values (v_po.id, v_item_id, v_name, v_qty, v_cost);
  end loop;

  return v_po;
end;
$$;

------------------------------------------------------------------------
-- 5. Function permissions
------------------------------------------------------------------------
revoke all on function public.ensure_my_business() from public, anon;
revoke all on function public.add_employee(text) from public, anon;
revoke all on function public.create_purchase_order(uuid, text, date, jsonb, boolean) from public, anon;
revoke all on function public.is_business_manager(uuid) from public, anon;
grant execute on function public.ensure_my_business() to authenticated;
grant execute on function public.add_employee(text) to authenticated;
grant execute on function public.create_purchase_order(uuid, text, date, jsonb, boolean) to authenticated;
grant execute on function public.is_business_manager(uuid) to authenticated;
