-- 0131_initialize_legacy_sale_payments.sql
-- One-time initialization for pre-migration sales.
-- This deliberately does NOT create a Finance transaction because the
-- legacy sale already has its original sale-income transaction.

create or replace function public.initialize_legacy_sale_payment(
  p_sale_id uuid,
  p_received_amount numeric,
  p_paid_at date default current_date,
  p_notes text default null
)
returns void
language plpgsql
security definer
set search_path = public
as $function$
declare
  v_sale public.sales%rowtype;
  v_status text;
begin
  if not public.farm_can_write() then
    raise exception 'Write access denied';
  end if;

  if p_received_amount is null or p_received_amount < 0 then
    raise exception 'Received amount cannot be negative';
  end if;

  select *
    into v_sale
  from public.sales
  where id = p_sale_id
  for update;

  if not found then
    raise exception 'Sale not found';
  end if;

  if coalesce(v_sale.payment_status, 'legacy') <> 'legacy' then
    raise exception 'Only legacy sales can be initialized';
  end if;

  if p_received_amount > v_sale.total_amount then
    raise exception 'Received amount cannot exceed the sale total';
  end if;

  v_status := case
    when p_received_amount >= v_sale.total_amount then 'paid'
    when p_received_amount > 0 then 'partially_paid'
    else 'due'
  end;

  update public.sales
  set
    paid_amount = p_received_amount,
    payment_status = v_status
  where id = p_sale_id;

  -- Keep the historical receipt in the payment ledger, but do not create
  -- a Finance row or link it to the pre-existing full-sale Finance entry.
  if p_received_amount > 0 then
    insert into public.sale_payments (
      sale_id,
      amount,
      paid_at,
      notes,
      finance_transaction_id
    )
    values (
      p_sale_id,
      p_received_amount,
      coalesce(p_paid_at, v_sale.sold_at),
      coalesce(nullif(trim(p_notes), ''), 'Legacy payment history'),
      null
    );
  end if;
end;
$function$;

revoke all on function public.initialize_legacy_sale_payment(uuid, numeric, date, text)
  from public, anon;

grant execute on function public.initialize_legacy_sale_payment(uuid, numeric, date, text)
  to authenticated;
