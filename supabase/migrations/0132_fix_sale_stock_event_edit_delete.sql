-- 0132_fix_sale_stock_event_edit_delete.sql
-- Fix sale edits so metadata-only changes do not reverse/recreate stock events.
-- Stock-affecting changes still use the guarded event reversal workflow.
-- Delete continues to require a safe stock-event reversal.

begin;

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
  v_stock_changed boolean;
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
    select 1
    from public.farm_projects
    where id = v_project_id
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

  v_total := greatest((v_sale_quantity * p_unit_price) - p_discount, 0);

  /*
   * A stock event is changed only when its stock identity, deducted
   * quantity, or effective date changes.
   *
   * In particular, editing customer/price/discount/notes/product labels
   * must preserve the original event id and must not replay stock movement.
   *
   * A legacy sale with no stock_event_id is not silently backfilled just
   * because the user edits unrelated sale details.
   */
  v_stock_changed :=
       v_existing.entity_id is distinct from p_entity_id
    or v_existing.stock_quantity is distinct from p_stock_quantity
    or v_existing.sold_at is distinct from p_sold_at;

  if v_stock_changed then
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
  else
    -- Keep the existing event linked, including NULL for legacy/no-stock sales.
    v_stock_event_id := v_existing.stock_event_id;
  end if;

  update public.sales
  set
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

  update public.finance_transactions
  set
    amount = v_total,
    project_id = v_project_id,
    entity_id = p_entity_id,
    occurred_at = p_sold_at,
    notes = p_notes
  where sale_id = p_sale_id
    and type = 'income';

  if not found then
    raise exception 'Linked Finance transaction not found';
  end if;
end;
$function$;


-- Keep deletion safe: a linked stock event must be reversible before the
-- sale and its Finance income row can be removed. The existing
-- reverse_entity_event() guard intentionally blocks deletion if a later
-- unreversed quantity/lifecycle event depends on this sale's stock history.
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


revoke all on function public.update_sale(
  uuid,numeric,text,numeric,numeric,text,date,text,uuid,uuid,text,numeric,text,text,numeric,text
) from public;

revoke all on function public.delete_sale(uuid) from public;

grant execute on function public.update_sale(
  uuid,numeric,text,numeric,numeric,text,date,text,uuid,uuid,text,numeric,text,text,numeric,text
) to authenticated;

grant execute on function public.delete_sale(uuid) to authenticated;

commit;
