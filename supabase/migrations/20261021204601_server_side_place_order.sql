-- Server-side order placement: the database, not the browser, decides prices,
-- currency conversion, discounts, delivery fee, totals and commission.

-- 1. Delivery options (admin-editable; fees may be in any supported currency)
create table public.delivery_options (
  id text primary key,
  label text not null,
  description text,
  fee_cents integer not null check (fee_cents >= 0),
  currency text not null default 'USD' references public.currencies(code),
  active boolean not null default true,
  sort_order integer not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

insert into public.delivery_options (id, label, description, fee_cents, currency, sort_order) values
  ('express',  'Express',         '1–3 days',    1200, 'USD', 1),
  ('standard', 'Standard',        '3–7 days',     500, 'USD', 2),
  ('pickup',   'Boutique pickup', 'Ready today',    0, 'USD', 3);

create trigger delivery_options_updated_at
  before update on public.delivery_options
  for each row execute function public.set_updated_at();

alter table public.delivery_options enable row level security;
create policy "Anyone can read delivery options" on public.delivery_options for select using (true);
create policy "Admins manage delivery options" on public.delivery_options for all
  using (public.has_role(auth.uid(), 'admin')) with check (public.has_role(auth.uid(), 'admin'));

-- 2. Break orders down so reports and the ledger can reconcile
alter table public.orders
  add column if not exists subtotal_cents integer not null default 0,
  add column if not exists delivery_fee_cents integer not null default 0,
  add column if not exists delivery_option text;

update public.orders o
set subtotal_cents = coalesce((select sum(oi.unit_price_cents * oi.quantity) from public.order_items oi where oi.order_id = o.id), 0);
update public.orders
set delivery_fee_cents = greatest(total_cents - subtotal_cents + discount_cents, 0);

-- 3. place_order
create or replace function public.place_order(
  p_items jsonb,
  p_delivery_option text,
  p_coupon_code text,
  p_shipping jsonb
) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_buyer uuid := auth.uid();
  v_order_id uuid;
  v_opt public.delivery_options%rowtype;
  v_req record;
  v_prod public.products%rowtype;
  v_unit bigint;
  v_image text;
  v_subtotal bigint := 0;
  v_discount bigint := 0;
  v_fee bigint := 0;
  v_total bigint;
  v_sellers uuid[];
  v_cpn record;
  v_seller_sub bigint;
  v_d bigint;
  v_disc jsonb := '{}'::jsonb;
  v_code text := nullif(btrim(coalesce(p_coupon_code, '')), '');
  v_applied_code text := null;
  v_seller uuid;
  v_item record;
  v_n integer;
  v_i integer;
  v_remaining bigint;
  v_alloc bigint;
  v_gross bigint;
  v_q record;
begin
  if v_buyer is null then raise exception 'Please sign in to place an order'; end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'Your bag is empty';
  end if;
  if jsonb_array_length(p_items) > 50 then raise exception 'Too many items in one order'; end if;
  if p_shipping is null or jsonb_typeof(p_shipping) <> 'object' then
    raise exception 'Delivery details are required';
  end if;

  select * into v_opt from public.delivery_options where id = p_delivery_option and active;
  if not found then raise exception 'Please choose a delivery option'; end if;

  insert into public.orders (buyer_id, currency, shipping_address)
  values (v_buyer, 'KES', p_shipping)
  returning id into v_order_id;

  -- Items: prices come from the products table, never from the browser
  for v_req in
    select (e ->> 'product_id')::uuid as product_id, sum((e ->> 'quantity')::integer) as qty
    from jsonb_array_elements(p_items) e
    group by 1
    order by 1
  loop
    if v_req.qty is null or v_req.qty < 1 or v_req.qty > 99 then
      raise exception 'Invalid quantity';
    end if;
    select * into v_prod from public.products where id = v_req.product_id and published;
    if not found then raise exception 'An item in your bag is no longer available'; end if;
    if v_prod.stock < v_req.qty then
      raise exception '% only has % left in stock', v_prod.title, v_prod.stock;
    end if;

    v_unit := public.convert_cents(coalesce(v_prod.sale_price_cents, v_prod.price_cents), v_prod.currency, 'KES');
    if v_unit is null or v_unit <= 0 then
      raise exception 'Prices are temporarily unavailable, please try again';
    end if;

    v_image := coalesce(v_prod.images[1], v_prod.image_front);
    insert into public.order_items (order_id, product_id, seller_id, title, unit_price_cents, quantity, image_url)
    values (v_order_id, v_prod.id, v_prod.owner_id, v_prod.title, v_unit, v_req.qty, v_image);
    v_subtotal := v_subtotal + v_unit * v_req.qty;
  end loop;

  -- Coupons: validated and redeemed here, discount per seller
  if v_code is not null then
    select array_agg(distinct seller_id) into v_sellers from public.order_items where order_id = v_order_id;
    for v_cpn in select * from public.validate_coupon(v_code, v_sellers) loop
      select coalesce(sum(unit_price_cents::bigint * quantity), 0) into v_seller_sub
      from public.order_items where order_id = v_order_id and seller_id = v_cpn.seller_id;

      if v_cpn.discount_type = 'percentage' then
        v_d := least(v_seller_sub, round(v_seller_sub * v_cpn.discount_value / 100.0));
      else
        -- fixed coupon amounts are stored in USD cents
        v_d := least(v_seller_sub, coalesce(public.convert_cents(v_cpn.discount_value, 'USD', 'KES'), 0));
      end if;

      if v_d > 0 and public.redeem_coupon(v_cpn.coupon_id) then
        v_discount := v_discount + v_d;
        v_disc := v_disc || jsonb_build_object(v_cpn.seller_id::text, v_d);
        v_applied_code := v_code;
      end if;
    end loop;
  end if;

  -- Commission records (pending until the order is completed)
  for v_seller in select distinct seller_id from public.order_items where order_id = v_order_id loop
    select coalesce(sum(unit_price_cents::bigint * quantity), 0), count(*)
      into v_seller_sub, v_n
    from public.order_items where order_id = v_order_id and seller_id = v_seller;

    v_d := coalesce((v_disc ->> v_seller::text)::bigint, 0);
    v_remaining := v_d;
    v_i := 0;

    for v_item in
      select oi.id, oi.unit_price_cents::bigint * oi.quantity as line,
             p.boutique_id, p.commission_category_id
      from public.order_items oi
      join public.products p on p.id = oi.product_id
      where oi.order_id = v_order_id and oi.seller_id = v_seller
      order by oi.id
    loop
      v_i := v_i + 1;
      if v_i = v_n then
        v_alloc := v_remaining;
      elsif v_seller_sub > 0 then
        v_alloc := round(v_item.line::numeric * v_d / v_seller_sub);
      else
        v_alloc := 0;
      end if;
      v_remaining := v_remaining - v_alloc;
      v_gross := greatest(v_item.line - v_alloc, 0);

      select * into v_q
      from public.quote_commission(v_gross, v_item.boutique_id, v_item.commission_category_id, now());

      insert into public.commission_records (
        order_id, order_item_id, boutique_id, seller_id, category_id, promotion_id,
        rate_bps, gross_cents, commission_cents, seller_net_cents, status
      ) values (
        v_order_id, v_item.id, v_item.boutique_id, v_seller, v_item.commission_category_id, v_q.promotion_id,
        v_q.rate_bps, v_gross, v_q.commission_cents, v_q.seller_net_cents, 'pending'
      );
    end loop;
  end loop;

  -- Delivery fee is separate from product prices and from commission
  v_fee := coalesce(public.convert_cents(v_opt.fee_cents, v_opt.currency, 'KES'), 0);
  v_total := greatest(v_subtotal - v_discount, 0) + v_fee;

  update public.orders
  set total_cents = v_total,
      subtotal_cents = v_subtotal,
      discount_cents = v_discount,
      delivery_fee_cents = v_fee,
      delivery_option = v_opt.id,
      coupon_code = v_applied_code
  where id = v_order_id;

  return jsonb_build_object(
    'order_id', v_order_id,
    'currency', 'KES',
    'subtotal_cents', v_subtotal,
    'discount_cents', v_discount,
    'delivery_fee_cents', v_fee,
    'total_cents', v_total
  );
end;
$$;

revoke all on function public.place_order(jsonb, text, text, jsonb) from public, anon;
grant execute on function public.place_order(jsonb, text, text, jsonb) to authenticated;

notify pgrst, 'reload schema';;
