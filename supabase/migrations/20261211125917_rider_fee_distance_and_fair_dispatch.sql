-- Settings (admin editable): all money in cents of KES (100 = KES 1)
create table if not exists public.delivery_settings (
  id boolean primary key default true check (id),
  base_fee_cents integer not null default 5000 check (base_fee_cents >= 0),
  per_km_cents integer not null default 2500 check (per_km_cents >= 0),
  min_fee_cents integer not null default 0 check (min_fee_cents >= 0),
  road_factor numeric not null default 1.3 check (road_factor >= 1),
  fallback_km numeric not null default 5 check (fallback_km >= 0),
  rider_min_daily integer not null default 5 check (rider_min_daily >= 0),
  rider_max_daily integer not null default 10,
  updated_at timestamptz not null default now(),
  check (rider_max_daily >= rider_min_daily)
);
insert into public.delivery_settings (id) values (true) on conflict (id) do nothing;
alter table public.delivery_settings enable row level security;
drop policy if exists "Signed-in users read delivery settings" on public.delivery_settings;
create policy "Signed-in users read delivery settings" on public.delivery_settings for select to authenticated using (true);
drop policy if exists "Admins manage delivery settings" on public.delivery_settings;
create policy "Admins manage delivery settings" on public.delivery_settings for all to authenticated
  using (public.has_role(auth.uid(), 'admin'::app_role)) with check (public.has_role(auth.uid(), 'admin'::app_role));
drop trigger if exists delivery_settings_updated_at on public.delivery_settings;
create trigger delivery_settings_updated_at before update on public.delivery_settings for each row execute function public.set_updated_at();

-- Private pickup locations (kept off the public boutiques table)
create table if not exists public.boutique_locations (
  boutique_id uuid primary key references public.boutiques(id) on delete cascade,
  latitude double precision not null check (latitude between -90 and 90),
  longitude double precision not null check (longitude between -180 and 180),
  updated_at timestamptz not null default now()
);
alter table public.boutique_locations enable row level security;
drop policy if exists "Owner reads own boutique location" on public.boutique_locations;
create policy "Owner reads own boutique location" on public.boutique_locations for select to authenticated
  using (exists (select 1 from public.boutiques b where b.id = boutique_locations.boutique_id and b.owner_id = auth.uid()));
drop policy if exists "Owner adds own boutique location" on public.boutique_locations;
create policy "Owner adds own boutique location" on public.boutique_locations for insert to authenticated
  with check (exists (select 1 from public.boutiques b where b.id = boutique_locations.boutique_id and b.owner_id = auth.uid()));
drop policy if exists "Owner updates own boutique location" on public.boutique_locations;
create policy "Owner updates own boutique location" on public.boutique_locations for update to authenticated
  using (exists (select 1 from public.boutiques b where b.id = boutique_locations.boutique_id and b.owner_id = auth.uid()))
  with check (exists (select 1 from public.boutiques b where b.id = boutique_locations.boutique_id and b.owner_id = auth.uid()));
drop policy if exists "Admins read boutique locations" on public.boutique_locations;
create policy "Admins read boutique locations" on public.boutique_locations for select to authenticated
  using (public.has_role(auth.uid(), 'admin'::app_role));
drop trigger if exists boutique_locations_updated_at on public.boutique_locations;
create trigger boutique_locations_updated_at before update on public.boutique_locations for each row execute function public.set_updated_at();

-- Coordinates on customer addresses and tracking columns on orders
alter table public.addresses add column if not exists latitude double precision check (latitude between -90 and 90);
alter table public.addresses add column if not exists longitude double precision check (longitude between -180 and 180);
alter table public.orders add column if not exists delivery_distance_km numeric;
alter table public.orders add column if not exists delivery_assigned_at timestamptz;
create index if not exists orders_delivery_agent_day_idx on public.orders (delivery_agent_id, delivery_assigned_at);

-- Straight-line distance in km
create or replace function public.distance_km(lat1 double precision, lon1 double precision, lat2 double precision, lon2 double precision)
returns numeric language sql immutable parallel safe set search_path to 'public' as $function$
  select (2 * 6371 * asin(least(1, sqrt(
    power(sin(radians(lat2 - lat1) / 2), 2) +
    cos(radians(lat1)) * cos(radians(lat2)) * power(sin(radians(lon2 - lon1) / 2), 2)
  ))))::numeric
$function$;

-- Rider fee: base + per km (road distance = straight line x road_factor), farthest boutique to the customer
create or replace function public.delivery_fee_for(p_boutique_ids uuid[], p_shipping jsonb)
returns table(fee_cents bigint, km numeric, used_fallback boolean)
language plpgsql stable security definer set search_path to 'public' as $function$
declare
  s public.delivery_settings%rowtype;
  v_lat double precision;
  v_lng double precision;
  v_km numeric := 0;
  v_d numeric;
  v_found integer := 0;
  v_missing boolean := false;
  b record;
begin
  select * into s from public.delivery_settings where id;
  begin
    v_lat := nullif(p_shipping ->> 'latitude', '')::double precision;
    v_lng := nullif(p_shipping ->> 'longitude', '')::double precision;
  exception when others then
    v_lat := null; v_lng := null;
  end;

  if p_boutique_ids is null or cardinality(p_boutique_ids) = 0
     or v_lat is null or v_lng is null
     or v_lat < -90 or v_lat > 90 or v_lng < -180 or v_lng > 180 then
    v_missing := true;
  else
    for b in select bl.latitude, bl.longitude from public.boutique_locations bl where bl.boutique_id = any(p_boutique_ids) loop
      v_found := v_found + 1;
      v_d := public.distance_km(b.latitude, b.longitude, v_lat, v_lng) * s.road_factor;
      if v_d > v_km then v_km := v_d; end if;
    end loop;
    if v_found < cardinality(p_boutique_ids) then v_missing := true; end if;
  end if;

  if v_missing then v_km := s.fallback_km; end if;
  v_km := round(v_km, 1);

  fee_cents := greatest(s.min_fee_cents::bigint, (round((s.base_fee_cents + s.per_km_cents * v_km) / 100.0)::bigint) * 100);
  km := v_km;
  used_fallback := v_missing;
  return next;
end $function$;
revoke execute on function public.delivery_fee_for(uuid[], jsonb) from public, anon;
grant execute on function public.delivery_fee_for(uuid[], jsonb) to authenticated;

-- Fair-share dispatch: fewest orders first until everyone has the daily minimum, then random until the daily cap
create or replace function public.pick_delivery_agent() returns uuid
language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
declare
  s public.delivery_settings%rowtype;
  v_agent uuid;
  v_today date := (now() at time zone 'Africa/Nairobi')::date;
begin
  perform pg_advisory_xact_lock(hashtext('maelove.pick_delivery_agent'));
  select * into s from public.delivery_settings where id;

  select da.id into v_agent
  from public.delivery_agents da
  left join public.orders o on o.delivery_agent_id = da.id
    and o.delivery_assigned_at is not null
    and (o.delivery_assigned_at at time zone 'Africa/Nairobi')::date = v_today
    and o.status not in ('cancelled', 'failed')
  where da.active
  group by da.id
  having count(o.id) < s.rider_min_daily
  order by count(o.id) asc, random()
  limit 1;

  if v_agent is null then
    select da.id into v_agent
    from public.delivery_agents da
    left join public.orders o on o.delivery_agent_id = da.id
      and o.delivery_assigned_at is not null
      and (o.delivery_assigned_at at time zone 'Africa/Nairobi')::date = v_today
      and o.status not in ('cancelled', 'failed')
    where da.active
    group by da.id
    having count(o.id) < s.rider_max_daily
    order by random()
    limit 1;
  end if;

  return v_agent;
end $function$;
revoke execute on function public.pick_delivery_agent() from public, anon, authenticated;

create or replace function public.auto_assign_delivery_agent() returns trigger
language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
declare
  v_agent uuid;
begin
  if new.status = 'shipped' and old.status is distinct from new.status and new.delivery_agent_id is null then
    v_agent := public.pick_delivery_agent();
    if v_agent is not null then
      new.delivery_agent_id := v_agent;
      new.delivery_assigned_at := now();
    end if;
  end if;
  return new;
end;
$function$;

-- Admin tool: hand out shipped orders that were waiting because every rider was at the daily cap
create or replace function public.assign_unassigned_deliveries() returns integer
language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
declare
  v_o record;
  v_agent uuid;
  v_n integer := 0;
begin
  if auth.uid() is null or not public.has_role(auth.uid(), 'admin') then
    raise exception 'Admins only';
  end if;
  for v_o in
    select id from public.orders
    where status = 'shipped' and delivery_agent_id is null and delivery_status is distinct from 'delivered'
    order by created_at
  loop
    v_agent := public.pick_delivery_agent();
    exit when v_agent is null;
    update public.orders set delivery_agent_id = v_agent, delivery_assigned_at = now() where id = v_o.id;
    v_n := v_n + 1;
  end loop;
  return v_n;
end $function$;
revoke execute on function public.assign_unassigned_deliveries() from public, anon;
grant execute on function public.assign_unassigned_deliveries() to authenticated;

-- Checkout: standard delivery is now priced by distance; the rider keeps 100% of it
create or replace function public.place_order(p_items jsonb, p_delivery_option text, p_coupon_code text, p_shipping jsonb)
returns jsonb
language plpgsql security definer set search_path to 'public' as $function$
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
  v_boutiques uuid[];
  v_km numeric;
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

  -- Delivery fee is separate from product prices and from commission.
  -- Standard delivery: KES base + KES per km (rider keeps 100%). Other options keep their fixed fee.
  if v_opt.id = 'standard' then
    select array_agg(distinct p.boutique_id) into v_boutiques
    from public.order_items oi
    join public.products p on p.id = oi.product_id
    where oi.order_id = v_order_id;
    select f.fee_cents, f.km into v_fee, v_km from public.delivery_fee_for(v_boutiques, p_shipping) f;
  else
    v_fee := coalesce(public.convert_cents(v_opt.fee_cents, v_opt.currency, 'KES'), 0);
  end if;
  v_total := greatest(v_subtotal - v_discount, 0) + v_fee;

  update public.orders
  set total_cents = v_total,
      subtotal_cents = v_subtotal,
      discount_cents = v_discount,
      delivery_fee_cents = v_fee,
      delivery_option = v_opt.id,
      delivery_distance_km = v_km,
      coupon_code = v_applied_code
  where id = v_order_id;

  return jsonb_build_object(
    'order_id', v_order_id,
    'currency', 'KES',
    'subtotal_cents', v_subtotal,
    'discount_cents', v_discount,
    'delivery_fee_cents', v_fee,
    'delivery_distance_km', v_km,
    'total_cents', v_total
  );
end;
$function$;;
