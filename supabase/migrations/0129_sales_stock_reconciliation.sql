-- 0129_sales_stock_reconciliation.sql
-- Automatically reconcile entity stock for new/edited/deleted sales.
-- Historical sales are deliberately not backfilled.

begin;

alter table public.sales
  add column if not exists stock_event_id uuid;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'sales_stock_event_id_fkey'
      and conrelid = 'public.sales'::regclass
  ) then
    alter table public.sales
      add constraint sales_stock_event_id_fkey
      foreign key (stock_event_id)
      references public.entity_events(id)
      on delete restrict;
  end if;
end;
$$;

create unique index if not exists sales_stock_event_id_uidx
  on public.sales(stock_event_id)
  where stock_event_id is not null;

comment on column public.sales.stock_event_id is
  'Entity event applying this sale to tracked stock. NULL means no stock movement was applied.';


-- Internal stock movement helper.
create or replace function public.apply_sale_stock_event(
  p_entity_id uuid,
  p_stock_quantity numeric,
  p_sold_at date
)
returns uuid
language plpgsql
security definer
set search_path = public
as $function$
declare
  v_entity public.farm_entities%rowtype;
  v_event_id uuid;
  v_quantity numeric;
begin
  if not public.farm_can_write() then
    raise exception 'Write access denied';
  end if;

  if p_entity_id is null then
    return null;
  end if;

  select * into v_entity
  from public.farm_entities
  where id = p_entity_id
  for update;

  if not found then
    raise exception 'Farm entity not found';
  end if;

  -- Area entities represent land/space, not countable stock.
  if v_entity.tracking_mode = 'area' then
    return null;
  end if;

  if v_entity.status <> 'active' then
    raise exception 'Only active entities can be sold';
  end if;

  if v_entity.tracking_mode = 'individual' then
    if coalesce(p_stock_quantity, 1) <> 1 then
      raise exception 'An individually tracked entity sale must represent exactly one entity';
    end if;

    if coalesce(v_entity.quantity, 0) < 1 then
      raise exception 'This individual entity is not currently available';
    end if;

    insert into public.entity_events(entity_id, type, payload, occurred_at)
    values (
      p_entity_id,
      'sale',
      jsonb_build_object('quantity', 1, 'source', 'sales'),
      p_sold_at
    )
    returning id into v_event_id;

    update public.farm_entities
    set quantity = 0, status = 'sold'
    where id = p_entity_id;

    return v_event_id;
  end if;

  if v_entity.tracking_mode = 'group' then
    if p_stock_quantity is null or p_stock_quantity = 0 then
      return null;
    end if;

    if p_stock_quantity < 0
       or p_stock_quantity <> floor(p_stock_quantity) then
      raise exception 'Group stock quantity must be a positive whole number';
    end if;

    v_quantity := coalesce(v_entity.quantity, 0);
    if p_stock_quantity > v_quantity then
      raise exception
        'Sale stock quantity (%) exceeds available entity quantity (%)',
        p_stock_quantity, v_quantity;
    end if;

    insert into public.entity_events(entity_id, type, payload, occurred_at)
    values (
      p_entity_id,
      'sale',
      jsonb_build_object('quantity', p_stock_quantity, 'source', 'sales'),
      p_sold_at
    )
    returning id into v_event_id;

    update public.farm_entities
    set quantity = v_quantity - p_stock_quantity
    where id = p_entity_id;

    return v_event_id;
  end if;

  raise exception 'Unsupported entity tracking mode: %', v_entity.tracking_mode;
end;
$function$;

revoke all on function public.apply_sale_stock_event(uuid,numeric,date)
  from public, anon;
grant execute on function public.apply_sale_stock_event(uuid,numeric,date)
  to authenticated;


-- Record sale.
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
  p_sale_unit text default null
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
begin
  if not public.farm_can_write() then raise exception 'Write access denied'; end if;

  v_sale_quantity := coalesce(p_sale_quantity, p_quantity);
  v_sale_unit := coalesce(nullif(trim(p_sale_unit), ''), nullif(trim(p_unit), ''));

  if v_sale_quantity is null or v_sale_quantity <= 0 then raise exception 'Sale quantity must be greater than zero'; end if;
  if v_sale_unit is null then raise exception 'Sale unit is required'; end if;
  if p_unit_price is null or p_unit_price < 0 then raise exception 'Unit price cannot be negative'; end if;
  if p_discount is null or p_discount < 0 then raise exception 'Discount cannot be negative'; end if;
  if p_stock_quantity is not null and p_stock_quantity < 0 then raise exception 'Stock quantity cannot be negative'; end if;
  if coalesce(p_pricing_method, 'quantity') not in ('quantity', 'weight', 'fixed') then raise exception 'Invalid pricing method'; end if;

  if p_entity_id is not null then
    select fe.label into v_product_name
    from public.farm_entities fe
    where fe.id = p_entity_id and fe.status = 'active';
    if not found then raise exception 'Active farm entity not found'; end if;

    select fpe.project_id into v_project_id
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

  if v_project_id is null then raise exception 'Select a project when recording a sale without a farm entity'; end if;
  if not exists (select 1 from public.farm_projects where id = v_project_id) then raise exception 'Farm project not found'; end if;

  v_product_name := coalesce(nullif(trim(p_product_name), ''), v_product_name);
  if v_product_name is null then raise exception 'Product name is required when no farm entity is selected'; end if;

  v_total := greatest((v_sale_quantity * p_unit_price) - p_discount, 0);

  v_stock_event_id := public.apply_sale_stock_event(p_entity_id, p_stock_quantity, p_sold_at);

  insert into public.sales (
    entity_id, project_id, quantity, unit, unit_price, discount,
    customer_name, sold_at, notes, product_name, pricing_method,
    sale_quantity, sale_unit, stock_quantity, stock_unit, stock_event_id
  ) values (
    p_entity_id, v_project_id, v_sale_quantity, v_sale_unit,
    p_unit_price, p_discount, p_customer_name, p_sold_at, p_notes,
    v_product_name, coalesce(p_pricing_method, 'quantity'),
    v_sale_quantity, v_sale_unit, p_stock_quantity,
    nullif(trim(p_stock_unit), ''), v_stock_event_id
  ) returning id into v_sale_id;

  insert into public.finance_transactions (
    type, amount, category, project_id, entity_id, occurred_at, notes, sale_id
  ) values (
    'income', v_total, 'Sale', v_project_id, p_entity_id, p_sold_at, p_notes, v_sale_id
  );

  return v_sale_id;
end;
$function$;


-- Update sale. A linked event must be safely reversible first.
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
  if not public.farm_can_write() then raise exception 'Write access denied'; end if;

  select * into v_existing
  from public.sales where id = p_sale_id for update;
  if not found then raise exception 'Sale not found'; end if;

  v_sale_quantity := coalesce(p_sale_quantity, p_quantity, v_existing.sale_quantity);
  v_sale_unit := coalesce(nullif(trim(p_sale_unit), ''), nullif(trim(p_unit), ''), v_existing.sale_unit);

  if v_sale_quantity is null or v_sale_quantity <= 0 then raise exception 'Sale quantity must be greater than zero'; end if;
  if v_sale_unit is null then raise exception 'Sale unit is required'; end if;
  if p_unit_price is null or p_unit_price < 0 then raise exception 'Unit price cannot be negative'; end if;
  if p_discount is null or p_discount < 0 then raise exception 'Discount cannot be negative'; end if;
  if p_stock_quantity is not null and p_stock_quantity < 0 then raise exception 'Stock quantity cannot be negative'; end if;
  if coalesce(p_pricing_method, v_existing.pricing_method) not in ('quantity', 'weight', 'fixed') then raise exception 'Invalid pricing method'; end if;

  if p_entity_id is not null then
    select fe.label into v_product_name
    from public.farm_entities fe where fe.id = p_entity_id;
    if not found then raise exception 'Farm entity not found'; end if;

    select fpe.project_id into v_project_id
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
  if v_project_id is null then raise exception 'A project is required when no entity is selected'; end if;
  if not exists (select 1 from public.farm_projects where id = v_project_id) then raise exception 'Farm project not found'; end if;

  v_product_name := coalesce(nullif(trim(p_product_name), ''), v_product_name, v_existing.product_name);
  if v_product_name is null then raise exception 'Product name is required'; end if;

  v_total := greatest((v_sale_quantity * p_unit_price) - p_discount, 0);

  if v_existing.stock_event_id is not null then
    perform public.reverse_entity_event(
      v_existing.stock_event_id,
      'Sale edited: stock movement recalculated'
    );
  end if;

  v_stock_event_id := public.apply_sale_stock_event(p_entity_id, p_stock_quantity, p_sold_at);

  update public.sales set
    entity_id = p_entity_id,
    project_id = v_project_id,
    quantity = v_sale_quantity,
    unit = v_sale_unit,
    sale_quantity = v_sale_quantity,
    sale_unit = v_sale_unit,
    product_name = v_product_name,
    pricing_method = coalesce(p_pricing_method, v_existing.pricing_method),
    stock_quantity = p_stock_quantity,
    stock_unit = nullif(trim(p_stock_unit), ''),
    stock_event_id = v_stock_event_id,
    unit_price = p_unit_price,
    discount = p_discount,
    customer_name = p_customer_name,
    sold_at = p_sold_at,
    notes = p_notes
  where id = p_sale_id;

  update public.finance_transactions set
    amount = v_total,
    project_id = v_project_id,
    entity_id = p_entity_id,
    occurred_at = p_sold_at,
    notes = p_notes
  where sale_id = p_sale_id and type = 'income';

  if not found then raise exception 'Linked Finance transaction not found'; end if;
end;
$function$;


-- Delete sale. Historical unlinked sales are deleted without stock change.
create or replace function public.delete_sale(p_sale_id uuid)
returns void
language plpgsql
security invoker
set search_path = public
as $function$
declare
  v_sale public.sales%rowtype;
begin
  if not public.farm_can_write() then raise exception 'Write access denied'; end if;

  select * into v_sale
  from public.sales where id = p_sale_id for update;
  if not found then raise exception 'Sale not found'; end if;

  if v_sale.stock_event_id is not null then
    perform public.reverse_entity_event(
      v_sale.stock_event_id,
      'Sale deleted: stock restored'
    );
  end if;

  delete from public.finance_transactions
  where sale_id = p_sale_id and type = 'income';

  delete from public.sales where id = p_sale_id;
  if not found then raise exception 'Sale could not be deleted'; end if;
end;
$function$;


revoke all on function public.record_sale(uuid,numeric,text,numeric,numeric,text,date,text,uuid,text,numeric,text,text,numeric,text) from public;
revoke all on function public.update_sale(uuid,numeric,text,numeric,numeric,text,date,text,uuid,uuid,text,numeric,text,text,numeric,text) from public;
revoke all on function public.delete_sale(uuid) from public;

grant execute on function public.record_sale(uuid,numeric,text,numeric,numeric,text,date,text,uuid,text,numeric,text,text,numeric,text) to authenticated;
grant execute on function public.update_sale(uuid,numeric,text,numeric,numeric,text,date,text,uuid,uuid,text,numeric,text,text,numeric,text) to authenticated;
grant execute on function public.delete_sale(uuid) to authenticated;

commit;
