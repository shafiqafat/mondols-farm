
-- 0130_sales_partial_payments.sql
-- Add payment tracking to sales.
-- Existing sales remain Legacy; existing Finance records are untouched.

begin;

-- ---------------------------------------------------------
-- 1. Add payment fields to sales
-- ---------------------------------------------------------

alter table public.sales
  add column if not exists payment_status text not null default 'legacy',
  add column if not exists paid_amount numeric;

-- New sales start as Due with zero received.
alter table public.sales
  alter column payment_status set default 'due',
  alter column paid_amount set default 0;

alter table public.sales
  drop constraint if exists sales_payment_status_check;

alter table public.sales
  add constraint sales_payment_status_check
  check (payment_status in ('legacy', 'due', 'partially_paid', 'paid'));

alter table public.sales
  drop constraint if exists sales_paid_amount_check;

alter table public.sales
  add constraint sales_paid_amount_check
  check (paid_amount is null or paid_amount >= 0);

comment on column public.sales.payment_status is
  'Payment state. Legacy means historical payment state is unknown.';

comment on column public.sales.paid_amount is
  'Total amount received for this sale. NULL for legacy sales with unknown payment history.';


-- ---------------------------------------------------------
-- 2. Create individual sale payment records
-- ---------------------------------------------------------

create table if not exists public.sale_payments (
  id uuid primary key default gen_random_uuid(),

  sale_id uuid not null
    references public.sales(id)
    on delete cascade,

  amount numeric not null
    check (amount > 0),

  paid_at date not null default current_date,

  notes text,

  finance_transaction_id uuid unique
    references public.finance_transactions(id)
    on delete set null,

  created_at timestamptz not null default now()
);

create index if not exists sale_payments_sale_id_idx
  on public.sale_payments(sale_id);

create index if not exists sale_payments_paid_at_idx
  on public.sale_payments(paid_at);

alter table public.sale_payments enable row level security;

drop policy if exists sale_payments_select_policy
  on public.sale_payments;

create policy sale_payments_select_policy
  on public.sale_payments
  for select
  to authenticated
  using (public.farm_can_read());

-- Payment records are written through the RPC functions below.
revoke all on public.sale_payments from public, anon, authenticated;
grant select on public.sale_payments to authenticated;


-- ---------------------------------------------------------
-- 3. Internal helper: create a payment and Finance income
-- ---------------------------------------------------------

create or replace function public.create_sale_payment_internal(
  p_sale_id uuid,
  p_amount numeric,
  p_paid_at date,
  p_notes text default null
)
returns uuid
language plpgsql
security definer
set search_path = public
as $function$
declare
  v_sale public.sales%rowtype;
  v_payment_id uuid;
  v_finance_id uuid;
  v_new_paid numeric;
  v_new_status text;
begin
  if not public.farm_can_write() then
    raise exception 'Write access denied';
  end if;

  if p_amount is null or p_amount <= 0 then
    raise exception 'Payment amount must be greater than zero';
  end if;

  select *
  into v_sale
  from public.sales
  where id = p_sale_id
  for update;

  if not found then
    raise exception 'Sale not found';
  end if;

  if v_sale.payment_status = 'legacy' then
    raise exception 'Legacy sales must be reconciled before recording payments';
  end if;

  v_new_paid := coalesce(v_sale.paid_amount, 0) + p_amount;

  if v_new_paid > v_sale.total_amount then
    raise exception
      'Payment exceeds outstanding balance. Outstanding: %',
      v_sale.total_amount - coalesce(v_sale.paid_amount, 0);
  end if;

  -- Record actual cash received in Finance.
  insert into public.finance_transactions (
    type,
    amount,
    category,
    project_id,
    entity_id,
    occurred_at,
    notes,
    sale_id
  )
  values (
    'income',
    p_amount,
    'Sale Payment',
    v_sale.project_id,
    v_sale.entity_id,
    coalesce(p_paid_at, current_date),
    p_notes,
    v_sale.id
  )
  returning id into v_finance_id;

  -- Keep a separate payment history record.
  insert into public.sale_payments (
    sale_id,
    amount,
    paid_at,
    notes,
    finance_transaction_id
  )
  values (
    v_sale.id,
    p_amount,
    coalesce(p_paid_at, current_date),
    p_notes,
    v_finance_id
  )
  returning id into v_payment_id;

  v_new_status :=
    case
      when v_new_paid >= v_sale.total_amount then 'paid'
      when v_new_paid > 0 then 'partially_paid'
      else 'due'
    end;

  update public.sales
  set
    paid_amount = v_new_paid,
    payment_status = v_new_status
  where id = v_sale.id;

  return v_payment_id;
end;
$function$;

revoke all on function public.create_sale_payment_internal(uuid,numeric,date,text)
  from public, anon, authenticated;

grant execute on function public.create_sale_payment_internal(uuid,numeric,date,text)
  to authenticated;


-- ---------------------------------------------------------
-- 4. Public RPC: record a later payment
-- ---------------------------------------------------------

create or replace function public.record_sale_payment(
  p_sale_id uuid,
  p_amount numeric,
  p_paid_at date default current_date,
  p_notes text default null
)
returns uuid
language plpgsql
security definer
set search_path = public
as $function$
begin
  if not public.farm_can_write() then
    raise exception 'Write access denied';
  end if;

  return public.create_sale_payment_internal(
    p_sale_id,
    p_amount,
    p_paid_at,
    p_notes
  );
end;
$function$;

revoke all on function public.record_sale_payment(uuid,numeric,date,text)
  from public, anon;

grant execute on function public.record_sale_payment(uuid,numeric,date,text)
  to authenticated;


-- ---------------------------------------------------------
-- 5. Replace record_sale
--    Adds optional initial payment fields.
--    Keeps the 0129 stock reconciliation behavior.
-- ---------------------------------------------------------

drop function if exists public.record_sale(
  uuid,numeric,text,numeric,numeric,text,date,text,
  uuid,text,numeric,text,text,numeric,text
);

create or replace function public.record_sale(
  p_entity_id uuid default null,
  p_quantity numeric default null,
  p_unit text default null,
  p_unit_price numeric default 0,
  p_discount numeric default 0,
  p_customer_name text default null,
  p_sold_at date default current_date,
  p_notes text default null,
  p_project_id uuid default null,
  p_product_name text default null,
  p_stock_quantity numeric default null,
  p_stock_unit text default null,
  p_pricing_method text default 'quantity',
  p_sale_quantity numeric default null,
  p_sale_unit text default null,
  p_initial_payment_amount numeric default 0,
  p_initial_payment_date date default current_date,
  p_initial_payment_notes text default null
)
returns uuid
language plpgsql
security invoker
set search_path = public
as $function$
declare
  v_project_id uuid;
  v_sale_id uuid;
  v_stock_event_id uuid;
  v_total numeric;
  v_sale_quantity numeric;
  v_sale_unit text;
  v_product_name text;
  v_initial_payment numeric;
begin
  if not public.farm_can_write() then
    raise exception 'Write access denied';
  end if;

  v_sale_quantity := coalesce(p_sale_quantity, p_quantity);
  v_sale_unit := coalesce(
    nullif(trim(p_sale_unit), ''),
    nullif(trim(p_unit), '')
  );

  if v_sale_quantity is null or v_sale_quantity <= 0 then
    raise exception 'Sale quantity must be greater than zero';
  end if;

  if v_sale_unit is null then
    raise exception 'Sale unit is required';
  end if;

  if p_unit_price is null or p_unit_price < 0 then
    raise exception 'Unit price cannot be negative';
  end if;

  if p_discount is null or p_discount < 0 then
    raise exception 'Discount cannot be negative';
  end if;

  if p_stock_quantity is not null and p_stock_quantity < 0 then
    raise exception 'Stock quantity cannot be negative';
  end if;

  if coalesce(p_pricing_method, 'quantity')
     not in ('quantity', 'weight', 'fixed') then
    raise exception 'Invalid pricing method';
  end if;

  if p_entity_id is not null then
    select fe.label
    into v_product_name
    from public.farm_entities fe
    where fe.id = p_entity_id
      and fe.status = 'active';

    if not found then
      raise exception 'Active farm entity not found';
    end if;

    select fpe.project_id
    into v_project_id
    from public.farm_project_entities fpe
    where fpe.entity_id = p_entity_id
      and fpe.started_at <= p_sold_at
      and (fpe.ended_at is null or p_sold_at < fpe.ended_at)
    order by fpe.started_at desc
    limit 1;

    v_project_id := coalesce(v_project_id, p_project_id);
  else
    v_project_id := p_project_id;
  end if;

  if v_project_id is null then
    raise exception 'Select a project when recording a sale without a farm entity';
  end if;

  if not exists (
    select 1 from public.farm_projects where id = v_project_id
  ) then
    raise exception 'Farm project not found';
  end if;

  v_product_name := coalesce(
    nullif(trim(p_product_name), ''),
    v_product_name
  );

  if v_product_name is null then
    raise exception 'Product name is required when no farm entity is selected';
  end if;

  v_total := greatest(
    (v_sale_quantity * p_unit_price) - p_discount,
    0
  );

  v_initial_payment := coalesce(p_initial_payment_amount, 0);

  if v_initial_payment < 0 then
    raise exception 'Initial payment cannot be negative';
  end if;

  if v_initial_payment > v_total then
    raise exception 'Initial payment cannot exceed the sale total';
  end if;

  -- Apply stock movement exactly as in migration 0129.
  v_stock_event_id := public.apply_sale_stock_event(
    p_entity_id,
    p_stock_quantity,
    p_sold_at
  );

  insert into public.sales (
    entity_id,
    project_id,
    quantity,
    unit,
    unit_price,
    discount,
    customer_name,
    sold_at,
    notes,
    product_name,
    pricing_method,
    sale_quantity,
    sale_unit,
    stock_quantity,
    stock_unit,
    stock_event_id,
    payment_status,
    paid_amount
  )
  values (
    p_entity_id,
    v_project_id,
    v_sale_quantity,
    v_sale_unit,
    p_unit_price,
    p_discount,
    p_customer_name,
    p_sold_at,
    p_notes,
    v_product_name,
    coalesce(p_pricing_method, 'quantity'),
    v_sale_quantity,
    v_sale_unit,
    p_stock_quantity,
    nullif(trim(p_stock_unit), ''),
    v_stock_event_id,
    case
      when v_initial_payment >= v_total then 'paid'
      when v_initial_payment > 0 then 'partially_paid'
      else 'due'
    end,
    v_initial_payment
  )
  returning id into v_sale_id;

  -- No full-sale income is created here.
  -- Only money actually received is recorded.
  if v_initial_payment > 0 then
    perform public.create_sale_payment_internal(
      v_sale_id,
      v_initial_payment,
      coalesce(p_initial_payment_date, current_date),
      coalesce(p_initial_payment_notes, p_notes)
    );
  end if;

  return v_sale_id;
end;
$function$;


-- ---------------------------------------------------------
-- 6. Replace update_sale
--    Preserve stock reconciliation.
--    Never rewrite historical Finance payment entries.
-- ---------------------------------------------------------

create or replace function public.update_sale(
  p_sale_id uuid,
  p_quantity numeric default null,
  p_unit text default null,
  p_unit_price numeric default 0,
  p_discount numeric default 0,
  p_customer_name text default null,
  p_sold_at date default current_date,
  p_notes text default null,
  p_entity_id uuid default null,
  p_project_id uuid default null,
  p_product_name text default null,
  p_stock_quantity numeric default null,
  p_stock_unit text default null,
  p_pricing_method text default 'quantity',
  p_sale_quantity numeric default null,
  p_sale_unit text default null
)
returns void
language plpgsql
security invoker
set search_path = public
as $function$
declare
  v_existing public.sales%rowtype;
  v_project_id uuid;
  v_product_name text;
  v_sale_quantity numeric;
  v_sale_unit text;
  v_total numeric;
  v_stock_event_id uuid;
begin
  if not public.farm_can_write() then
    raise exception 'Write access denied';
  end if;

  select *
  into v_existing
  from public.sales
  where id = p_sale_id
  for update;

  if not found then
    raise exception 'Sale not found';
  end if;

  v_sale_quantity := coalesce(
    p_sale_quantity,
    p_quantity,
    v_existing.sale_quantity
  );

  v_sale_unit := coalesce(
    nullif(trim(p_sale_unit), ''),
    nullif(trim(p_unit), ''),
    v_existing.sale_unit
  );

  if v_sale_quantity is null or v_sale_quantity <= 0 then
    raise exception 'Sale quantity must be greater than zero';
  end if;

  if v_sale_unit is null then
    raise exception 'Sale unit is required';
  end if;

  if p_unit_price is null or p_unit_price < 0 then
    raise exception 'Unit price cannot be negative';
  end if;

  if p_discount is null or p_discount < 0 then
    raise exception 'Discount cannot be negative';
  end if;

  if p_stock_quantity is not null and p_stock_quantity < 0 then
    raise exception 'Stock quantity cannot be negative';
  end if;

  if coalesce(p_pricing_method, v_existing.pricing_method)
     not in ('quantity', 'weight', 'fixed') then
    raise exception 'Invalid pricing method';
  end if;

  if p_entity_id is not null then
    select fe.label
    into v_product_name
    from public.farm_entities fe
    where fe.id = p_entity_id;

    if not found then
      raise exception 'Farm entity not found';
    end if;

    select fpe.project_id
    into v_project_id
    from public.farm_project_entities fpe
    where fpe.entity_id = p_entity_id
      and fpe.started_at <= p_sold_at
      and (fpe.ended_at is null or p_sold_at < fpe.ended_at)
    order by fpe.started_at desc
    limit 1;

    v_project_id := coalesce(v_project_id, p_project_id);
  else
    v_project_id := p_project_id;
  end if;

  v_project_id := coalesce(v_project_id, v_existing.project_id);

  if v_project_id is null then
    raise exception 'A project is required when no entity is selected';
  end if;

  if not exists (
    select 1 from public.farm_projects where id = v_project_id
  ) then
    raise exception 'Farm project not found';
  end if;

  v_product_name := coalesce(
    nullif(trim(p_product_name), ''),
    v_product_name,
    v_existing.product_name
  );

  if v_product_name is null then
    raise exception 'Product name is required';
  end if;

  v_total := greatest(
    (v_sale_quantity * p_unit_price) - p_discount,
    0
  );

  -- Do not allow a new sale's total to fall below received payments.
  if v_existing.payment_status <> 'legacy'
     and v_total < coalesce(v_existing.paid_amount, 0) then
    raise exception
      'Sale total cannot be lower than the amount already received (%)',
      v_existing.paid_amount;
  end if;

  -- Reverse the previous stock event before applying the new one.
  if v_existing.stock_event_id is not null then
    perform public.reverse_entity_event(
      v_existing.stock_event_id,
      'Sale edited: stock movement recalculated'
    );
  end if;

  v_stock_event_id := public.apply_sale_stock_event(
    p_entity_id,
    p_stock_quantity,
    p_sold_at
  );

  update public.sales
  set
    entity_id = p_entity_id,
    project_id = v_project_id,
    quantity = v_sale_quantity,
    unit = v_sale_unit,
    sale_quantity = v_sale_quantity,
    sale_unit = v_sale_unit,
    product_name = v_product_name,
    pricing_method = coalesce(
      p_pricing_method,
      v_existing.pricing_method
    ),
    stock_quantity = p_stock_quantity,
    stock_unit = nullif(trim(p_stock_unit), ''),
    stock_event_id = v_stock_event_id,
    unit_price = p_unit_price,
    discount = p_discount,
    customer_name = p_customer_name,
    sold_at = p_sold_at,
    notes = p_notes
  where id = p_sale_id;

  -- Intentionally do not update finance_transactions.
  -- Payment entries represent money received on their actual dates.
end;
$function$;


-- ---------------------------------------------------------
-- 7. Replace delete_sale
--    Reverse stock and remove payment + Finance records.
-- ---------------------------------------------------------

create or replace function public.delete_sale(p_sale_id uuid)
returns void
language plpgsql
security invoker
set search_path = public
as $function$
declare
  v_sale public.sales%rowtype;
begin
  if not public.farm_can_write() then
    raise exception 'Write access denied';
  end if;

  select *
  into v_sale
  from public.sales
  where id = p_sale_id
  for update;

  if not found then
    raise exception 'Sale not found';
  end if;

  if v_sale.stock_event_id is not null then
    perform public.reverse_entity_event(
      v_sale.stock_event_id,
      'Sale deleted: stock restored'
    );
  end if;

  -- Remove payment ledger rows first.
  delete from public.sale_payments
  where sale_id = p_sale_id;

  -- Then remove all Finance income rows linked to the sale.
  delete from public.finance_transactions
  where sale_id = p_sale_id
    and type = 'income';

  delete from public.sales
  where id = p_sale_id;

  if not found then
    raise exception 'Sale could not be deleted';
  end if;
end;
$function$;


-- ---------------------------------------------------------
-- 8. Function permissions
-- ---------------------------------------------------------

revoke all on function public.record_sale(
  uuid,numeric,text,numeric,numeric,text,date,text,
  uuid,text,numeric,text,text,numeric,text,numeric,date,text
) from public, anon;

revoke all on function public.update_sale(
  uuid,numeric,text,numeric,numeric,text,date,text,
  uuid,uuid,text,numeric,text,text,numeric,text
) from public, anon;

revoke all on function public.delete_sale(uuid)
  from public, anon;

grant execute on function public.record_sale(
  uuid,numeric,text,numeric,numeric,text,date,text,
  uuid,text,numeric,text,text,numeric,text,numeric,date,text
) to authenticated;

grant execute on function public.update_sale(
  uuid,numeric,text,numeric,numeric,text,date,text,
  uuid,uuid,text,numeric,text,text,numeric,text
) to authenticated;

grant execute on function public.delete_sale(uuid)
  to authenticated;

commit;
