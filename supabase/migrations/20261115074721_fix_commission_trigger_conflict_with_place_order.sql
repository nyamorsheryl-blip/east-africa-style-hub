-- place_order() now creates commission records itself (with exact coupon allocation).
-- The statement trigger I added on order_items would insert them first and make place_order
-- fail with a duplicate key error, so remove it.
drop trigger if exists trg_order_items_commissions on public.order_items;
drop function if exists public.trg_order_items_commissions();

-- process_order_commissions stays as a safety net (orders not created through place_order),
-- but never overwrites existing records.
create or replace function public.process_order_commissions(p_order_id uuid)
returns void
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  v_order orders%rowtype;
  v_kes numeric;
  v_from numeric;
  v_fx numeric;
  v_coupon_seller uuid;
  v_base bigint;
begin
  select * into v_order from orders where id = p_order_id;
  if not found then
    return;
  end if;

  if v_order.status in ('cancelled', 'failed') then
    update commission_records set status = 'void'
    where order_id = p_order_id and status = 'pending';
    return;
  end if;

  if exists (select 1 from order_items where order_id = p_order_id)
     and not exists (select 1 from commission_records where order_id = p_order_id) then
    select rate_per_usd into v_kes from exchange_rates where currency_code = 'KES';
    select rate_per_usd into v_from from exchange_rates
      where currency_code = coalesce(v_order.currency, 'USD');
    if v_kes is null or v_from is null or v_from = 0 then
      raise warning 'process_order_commissions: missing FX rate, using fallback 130 KES per USD';
      v_fx := 130;
    else
      v_fx := v_kes / v_from;
    end if;

    if v_order.coupon_code is not null and v_order.discount_cents > 0 then
      select c.seller_id into v_coupon_seller
      from coupons c
      where upper(c.code) = upper(v_order.coupon_code)
        and c.seller_id in (select seller_id from order_items where order_id = p_order_id)
      limit 1;
    end if;

    select coalesce(sum(oi.unit_price_cents::bigint * oi.quantity), 0) into v_base
    from order_items oi
    where oi.order_id = p_order_id
      and (v_coupon_seller is null or oi.seller_id = v_coupon_seller);

    with lines as (
      select oi.id as item_id, oi.order_id, oi.seller_id, p.boutique_id, p.commission_category_id,
             oi.unit_price_cents::bigint * oi.quantity as line,
             (v_coupon_seller is null or oi.seller_id = v_coupon_seller) as eligible
      from order_items oi
      join products p on p.id = oi.product_id
      where oi.order_id = p_order_id
    ),
    net as (
      select l.*,
             greatest(0, l.line - case
               when l.eligible and v_base > 0 and v_order.discount_cents > 0
               then round(v_order.discount_cents::numeric * l.line / v_base)::bigint
               else 0 end) as net_amt
      from lines l
    )
    insert into commission_records
      (order_id, order_item_id, boutique_id, seller_id, category_id, promotion_id,
       rate_bps, gross_cents, commission_cents, seller_net_cents)
    select n.order_id, n.item_id, n.boutique_id, n.seller_id, n.commission_category_id,
           q.promotion_id, q.rate_bps, g.gross, q.commission_cents, q.seller_net_cents
    from net n
    cross join lateral (select round(n.net_amt::numeric * v_fx)::bigint as gross) g
    cross join lateral quote_commission(g.gross, n.boutique_id, n.commission_category_id, now()) q
    on conflict (order_item_id) do nothing;
  end if;

  if v_order.status in ('delivered', 'completed') and v_order.payment_status = 'paid' then
    with fin as (
      update commission_records
         set status = 'finalized', finalized_at = now()
       where order_id = p_order_id and status = 'pending'
      returning *
    )
    insert into ledger_entries
      (idempotency_key, entry_type, account, amount_cents, order_id, order_item_id,
       commission_record_id, boutique_id, seller_id, note)
    select 'finalize:' || id || ':seller_payable', 'sale_finalized', 'seller_payable',
           seller_net_cents, order_id, order_item_id, id, boutique_id, seller_id,
           'Seller earnings after commission'
      from fin
    union all
    select 'finalize:' || id || ':platform_commission', 'sale_finalized', 'platform_commission',
           commission_cents, order_id, order_item_id, id, boutique_id, seller_id,
           'Platform commission'
      from fin
    on conflict (idempotency_key) do nothing;
  end if;
end;
$function$;;
