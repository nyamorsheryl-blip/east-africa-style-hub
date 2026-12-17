alter table public.live_claims add column order_id uuid references public.orders(id) on delete set null;
create index live_claims_order_idx on public.live_claims (order_id) where order_id is not null;

-- Releases claims whose hold ran out. If the claimant's order was never paid, the order is marked failed and the one-of-one item goes back on sale.
create or replace function public.release_expired_claims()
returns integer language plpgsql security definer set search_path = public as $fn$
declare v_c record; v_n integer := 0;
begin
  for v_c in
    select id, product_id, order_id from public.live_claims
    where status = 'held' and expires_at < now()
    for update skip locked
  loop
    if v_c.order_id is not null and exists (select 1 from public.orders o where o.id = v_c.order_id and o.payment_status <> 'paid') then
      update public.orders set payment_status = 'failed' where id = v_c.order_id and payment_status = 'unpaid';
      update public.products set stock = 1 where id = v_c.product_id and stock = 0;
    end if;
    update public.live_claims set status = 'expired' where id = v_c.id;
    v_n := v_n + 1;
  end loop;
  return v_n;
end $fn$;

-- A buyer taps Claim during a live: the item is held for them for 10 minutes.
create or replace function public.claim_live_item(p_session_id uuid, p_product_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $fn$
declare
  v_buyer uuid := auth.uid();
  v_s public.live_sessions%rowtype;
  v_p public.products%rowtype;
  v_claim public.live_claims%rowtype;
begin
  if v_buyer is null then raise exception 'Please sign in to claim items'; end if;
  perform public.release_expired_claims();

  select * into v_s from public.live_sessions where id = p_session_id;
  if not found or v_s.status <> 'live' then raise exception 'This live is not running right now'; end if;

  select * into v_p from public.products where id = p_product_id and published for update;
  if not found or v_p.owner_id <> v_s.owner_id then raise exception 'That item is not part of this live'; end if;
  if v_p.owner_id = v_buyer then raise exception 'You cannot claim your own item'; end if;
  if v_p.stock < 1 then raise exception 'Sorry, this item has already been sold'; end if;

  begin
    insert into public.live_claims (session_id, product_id, buyer_id, expires_at)
    values (p_session_id, p_product_id, v_buyer, now() + interval '10 minutes')
    returning * into v_claim;
  exception when unique_violation then
    raise exception 'Someone else just claimed this item';
  end;

  return jsonb_build_object('claim_id', v_claim.id, 'product_id', v_claim.product_id, 'expires_at', v_claim.expires_at);
end $fn$;

-- Public view of which items in a live are taken (no buyer identity).
create or replace function public.live_claim_status(p_session_id uuid)
returns table (product_id uuid, status text, expires_at timestamptz)
language sql stable security definer set search_path = public as $fn$
  select c.product_id, c.status, c.expires_at
  from public.live_claims c
  where c.session_id = p_session_id
    and (c.status = 'paid' or (c.status = 'held' and c.expires_at > now()));
$fn$;

-- When an order is paid, its claim becomes paid (and a late payment keeps the item sold).
create or replace function public.live_claims_mark_paid()
returns trigger language plpgsql security definer set search_path = public as $fn$
declare v_c record;
begin
  if new.payment_status = 'paid' and old.payment_status is distinct from 'paid' then
    for v_c in select id, product_id, status from public.live_claims where order_id = new.id and status in ('held','expired') loop
      if v_c.status = 'expired' then
        update public.products set stock = 0 where id = v_c.product_id and stock = 1;
      end if;
      update public.live_claims set status = 'paid' where id = v_c.id;
    end loop;
  end if;
  return new;
end $fn$;
create trigger trg_live_claims_mark_paid after update of payment_status on public.orders
  for each row execute function public.live_claims_mark_paid();

-- place_order: unchanged except (1) expired claims are released first, (2) an item held or bought via a live claim by someone else is refused, (3) the claimant's hold is linked to the order and extended so payment can finish.
create or replace function public.place_order(p_items jsonb, p_delivery_option text, p_coupon_code text, p_shipping jsonb)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $fn$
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

  perform public.release_expired_claims();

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
    if exists (
      select 1 from public.live_claims c
      where c.product_id = v_prod.id and c.buyer_id <> v_buyer
        and (c.status = 'paid' or (c.status = 'held' and c.expires_at > now()))
    ) then
      raise exception '% was just claimed by someone else', v_prod.title;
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

  -- Live claims: tie the buyer's hold to this order and give payment time to finish
  update public.live_claims
  set order_id = v_order_id, expires_at = greatest(expires_at, now() + interval '30 minutes')
  where buyer_id = v_buyer and status = 'held' and expires_at > now()
    and product_id in (select product_id from public.order_items where order_id = v_order_id);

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
$fn$;

-- Privileges
revoke execute on function public.release_expired_claims() from public, anon;
revoke execute on function public.claim_live_item(uuid, uuid) from public, anon;
revoke execute on function public.live_claims_mark_paid() from public, anon, authenticated;
grant execute on function public.release_expired_claims() to authenticated, service_role;
grant execute on function public.claim_live_item(uuid, uuid) to authenticated, service_role;
grant execute on function public.live_claim_status(uuid) to anon, authenticated, service_role;
revoke execute on function public.place_order(jsonb, text, text, jsonb) from public, anon;
grant execute on function public.place_order(jsonb, text, text, jsonb) to authenticated, service_role;;
