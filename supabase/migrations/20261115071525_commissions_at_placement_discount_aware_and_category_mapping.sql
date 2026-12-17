-- 1) Map product text category -> commission category (best effort), backfill + keep future products mapped
create or replace function public.guess_commission_category(p_category text)
returns uuid
language sql
stable
set search_path to 'public'
as $$
  select id from public.commission_categories
  where slug = case
    when p_category ilike '%women%' then 'womens-clothing'
    when p_category ilike '%men%' then 'mens-clothing'
    when p_category ilike '%shoe%' or p_category ilike '%footwear%' or p_category ilike '%sneaker%' then 'shoes-footwear'
    when p_category ilike '%bag%' or p_category ilike '%accessor%' or p_category ilike '%jewel%' then 'bags-accessories'
    when p_category ilike '%beauty%' or p_category ilike '%cosmetic%' or p_category ilike '%skin%' then 'beauty-personal-care'
    when p_category ilike '%electronic%' or p_category ilike '%gadget%' then 'electronics-gadgets'
    when p_category ilike '%home%' or p_category ilike '%decor%' or p_category ilike '%living%' then 'home-living'
    when p_category ilike '%food%' or p_category ilike '%snack%' then 'food-snacks'
    when p_category ilike '%book%' or p_category ilike '%stationery%' then 'books-stationery'
    when p_category ilike '%handmade%' or p_category ilike '%craft%' then 'handmade-crafts'
    when p_category ilike '%sport%' or p_category ilike '%fitness%' then 'sports-fitness'
    else null end
  limit 1
$$;

create or replace function public.trg_products_default_commission_category()
returns trigger
language plpgsql
set search_path to 'public'
as $$
begin
  if new.commission_category_id is null then
    new.commission_category_id := public.guess_commission_category(new.category);
  end if;
  return new;
end $$;

drop trigger if exists trg_products_commission_category on public.products;
create trigger trg_products_commission_category
before insert or update of category on public.products
for each row execute function public.trg_products_default_commission_category();

update public.products
   set commission_category_id = public.guess_commission_category(category)
 where commission_category_id is null;

-- 2) Commission created at order placement, on the discounted price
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

  select rate_per_usd into v_kes from exchange_rates where currency_code = 'KES';
  select rate_per_usd into v_from from exchange_rates
    where currency_code = coalesce(v_order.currency, 'USD');
  if v_kes is null or v_from is null or v_from = 0 then
    raise warning 'process_order_commissions: missing FX rate, using fallback 130 KES per USD';
    v_fx := 130;
  else
    v_fx := v_kes / v_from;
  end if;

  -- Seller coupons discount only that seller's items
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

  -- Created at placement. Pending rows are recalculated during the first 10 minutes
  -- (covers items inserted in several statements); after that they are frozen.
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
             else 0 end) as net_usd
    from lines l
  )
  insert into commission_records
    (order_id, order_item_id, boutique_id, seller_id, category_id, promotion_id,
     rate_bps, gross_cents, commission_cents, seller_net_cents)
  select n.order_id, n.item_id, n.boutique_id, n.seller_id, n.commission_category_id,
         q.promotion_id, q.rate_bps, g.gross, q.commission_cents, q.seller_net_cents
  from net n
  cross join lateral (select round(n.net_usd::numeric * v_fx)::bigint as gross) g
  cross join lateral quote_commission(g.gross, n.boutique_id, n.commission_category_id, now()) q
  on conflict (order_item_id) do update
    set boutique_id = excluded.boutique_id,
        category_id = excluded.category_id,
        promotion_id = excluded.promotion_id,
        rate_bps = excluded.rate_bps,
        gross_cents = excluded.gross_cents,
        commission_cents = excluded.commission_cents,
        seller_net_cents = excluded.seller_net_cents,
        status = 'pending'
    where commission_records.status in ('pending', 'void')
      and commission_records.created_at > now() - interval '10 minutes';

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
$function$;

-- 3) Fire when order items are inserted (items arrive after the order row)
create or replace function public.trg_order_items_commissions()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
declare r record;
begin
  for r in select distinct order_id from new_items loop
    perform public.process_order_commissions(r.order_id);
  end loop;
  return null;
end $$;

drop trigger if exists trg_order_items_commissions on public.order_items;
create trigger trg_order_items_commissions
after insert on public.order_items
referencing new table as new_items
for each statement execute function public.trg_order_items_commissions();

-- Backfill: the existing order from today
select public.process_order_commissions(id) from public.orders;;
