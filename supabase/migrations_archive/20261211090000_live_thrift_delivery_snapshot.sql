-- Snapshot of live selling, thrift batches and delivery structures that were created directly in Supabase.
-- Safe to re-run: only creates what is missing.

create table if not exists public.thrift_batches (
  id uuid primary key default gen_random_uuid(),
  boutique_id uuid not null references public.boutiques(id) on delete cascade,
  owner_id uuid not null,
  title text not null check (char_length(title) between 1 and 120),
  description text,
  cover_url text,
  status text not null default 'draft' check (status in ('draft','published','archived')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists thrift_batches_boutique_idx on public.thrift_batches (boutique_id, status);

create table if not exists public.live_sessions (
  id uuid primary key default gen_random_uuid(),
  boutique_id uuid not null references public.boutiques(id) on delete cascade,
  owner_id uuid not null,
  batch_id uuid references public.thrift_batches(id) on delete set null,
  title text not null check (char_length(title) between 1 and 120),
  description text,
  status text not null default 'scheduled' check (status in ('scheduled','live','ended','cancelled')),
  scheduled_for timestamptz,
  started_at timestamptz,
  ended_at timestamptz,
  room_name text not null unique default ('ml-' || replace(gen_random_uuid()::text, '-', '')),
  featured_product_id uuid references public.products(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  item_started_at timestamptz,
  card_opens_at timestamptz
);
create index if not exists live_sessions_boutique_idx on public.live_sessions (boutique_id);
create index if not exists live_sessions_status_idx on public.live_sessions (status, scheduled_for);

create table if not exists public.live_claims (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references public.live_sessions(id) on delete cascade,
  product_id uuid not null references public.products(id) on delete cascade,
  buyer_id uuid not null,
  status text not null default 'held' check (status in ('held','paid','expired','cancelled')),
  expires_at timestamptz not null,
  created_at timestamptz not null default now(),
  order_id uuid references public.orders(id) on delete set null
);
create index if not exists live_claims_buyer_idx on public.live_claims (buyer_id, status);
create unique index if not exists live_claims_one_active_per_product on public.live_claims (product_id) where (status in ('held','paid'));
create index if not exists live_claims_order_idx on public.live_claims (order_id) where (order_id is not null);
create index if not exists live_claims_session_idx on public.live_claims (session_id);

create table if not exists public.delivery_agents (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null unique references auth.users(id) on delete cascade,
  vehicle_type text,
  phone text,
  active boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists public.delivery_options (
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

create table if not exists public.order_delivery_codes (
  order_id uuid primary key references public.orders(id) on delete cascade,
  code text not null unique,
  used_at timestamptz,
  used_by uuid,
  created_at timestamptz not null default now()
);

alter table public.products add column if not exists batch_id uuid;
alter table public.orders add column if not exists delivery_agent_id uuid;
alter table public.orders add column if not exists delivery_fee_cents integer default 0;
alter table public.orders add column if not exists delivery_option text;
alter table public.orders add column if not exists delivery_status text;
alter table public.profiles add column if not exists is_delivery boolean default false;

alter table public.thrift_batches enable row level security;
alter table public.live_sessions enable row level security;
alter table public.live_claims enable row level security;
alter table public.delivery_agents enable row level security;
alter table public.delivery_options enable row level security;
alter table public.order_delivery_codes enable row level security;

create or replace function public.thrift_touch_updated_at() returns trigger language plpgsql set search_path to 'public' as $function$
begin
  new.updated_at = now();
  return new;
end $function$;

create or replace function public.buyer_owns_order(p_order_id uuid) returns boolean language sql stable security definer set search_path to 'public' as $function$
  select exists (select 1 from orders where id = p_order_id and buyer_id = auth.uid());
$function$;

create or replace function public.live_now() returns timestamptz language sql stable set search_path to 'public' as $function$ select now() $function$;

create or replace function public.live_claim_status(p_session_id uuid)
returns table(product_id uuid, status text, expires_at timestamptz)
language sql stable security definer set search_path to 'public' as $function$
  select c.product_id, c.status, c.expires_at
  from public.live_claims c
  where c.session_id = p_session_id
    and (c.status = 'paid' or (c.status = 'held' and c.expires_at > now()));
$function$;

create or replace function public.release_expired_claims() returns integer language plpgsql security definer set search_path to 'public' as $function$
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
end $function$;

create or replace function public.live_pin_item(p_session_id uuid, p_product_id uuid) returns jsonb language plpgsql security definer set search_path to 'public' as $function$
declare
  v_s public.live_sessions%rowtype;
  v_p public.products%rowtype;
begin
  select * into v_s from public.live_sessions where id = p_session_id;
  if not found or v_s.owner_id is distinct from auth.uid() then raise exception 'Only the seller can control this live'; end if;
  if v_s.status <> 'live' then raise exception 'Start the live first'; end if;
  select * into v_p from public.products where id = p_product_id and owner_id = v_s.owner_id;
  if not found then raise exception 'That item is not in your inventory'; end if;
  if v_p.stock < 1 then raise exception 'That item is already sold'; end if;

  update public.live_sessions
  set featured_product_id = p_product_id,
      item_started_at = now(),
      card_opens_at = now() + interval '5 minutes'
  where id = p_session_id;

  return jsonb_build_object('product_id', p_product_id, 'card_opens_at', now() + interval '5 minutes');
end $function$;

create or replace function public.live_open_card(p_session_id uuid) returns jsonb language plpgsql security definer set search_path to 'public' as $function$
declare v_s public.live_sessions%rowtype;
begin
  select * into v_s from public.live_sessions where id = p_session_id;
  if not found or v_s.owner_id is distinct from auth.uid() then raise exception 'Only the seller can control this live'; end if;
  if v_s.status <> 'live' or v_s.featured_product_id is null then raise exception 'Pick an item to show first'; end if;
  update public.live_sessions set card_opens_at = now() where id = p_session_id;
  return jsonb_build_object('card_opens_at', now());
end $function$;

create or replace function public.live_clear_item(p_session_id uuid) returns void language plpgsql security definer set search_path to 'public' as $function$
begin
  update public.live_sessions
  set featured_product_id = null, item_started_at = null, card_opens_at = null
  where id = p_session_id and owner_id = auth.uid();
end $function$;

create or replace function public.claim_live_item(p_session_id uuid, p_product_id uuid) returns jsonb language plpgsql security definer set search_path to 'public' as $function$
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
  if v_s.featured_product_id is distinct from p_product_id or v_s.card_opens_at is null or now() < v_s.card_opens_at then
    raise exception 'The seller is still showing this item. Claim opens when the card appears';
  end if;
  if now() >= v_s.card_opens_at + interval '1 minute' then
    raise exception 'The claim window for this item has closed';
  end if;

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
end $function$;

create or replace function public.live_claims_mark_paid() returns trigger language plpgsql security definer set search_path to 'public' as $function$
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
end $function$;

create or replace function public.auto_assign_delivery_agent() returns trigger language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
declare
  agent_id uuid;
begin
  if new.status = 'shipped' and old.status is distinct from new.status and new.delivery_agent_id is null then
    select id into agent_id from delivery_agents where active = true order by random() limit 1;
    if agent_id is not null then
      new.delivery_agent_id := agent_id;
    end if;
  end if;
  return new;
end;
$function$;

create or replace function public.create_delivery_code() returns trigger language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
begin
  insert into public.order_delivery_codes (order_id, code)
  values (new.id, upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 12)))
  on conflict do nothing;
  return new;
end $function$;

create or replace function public.guard_delivery_confirmation() returns trigger language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
begin
  if new.delivery_status = 'delivered' and old.delivery_status is distinct from 'delivered'
     and coalesce(current_setting('maelove.qr_confirm', true), '') <> 'on'
     and auth.uid() is not null
     and not public.has_role(auth.uid(), 'admin') then
    raise exception 'Deliveries are confirmed by scanning the customer''s QR code';
  end if;
  return new;
end $function$;

create or replace function public.sync_delivery_status_to_order_status() returns trigger language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
begin
  if new.delivery_status = 'delivered' and old.delivery_status is distinct from new.delivery_status then
    new.status := 'delivered';
  end if;
  return new;
end;
$function$;

create or replace function public.confirm_delivery(p_code text) returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
declare
  v_agent uuid;
  v_code public.order_delivery_codes%rowtype;
  v_order public.orders%rowtype;
  v_fee int;
begin
  if auth.uid() is null then raise exception 'Please sign in'; end if;
  select id into v_agent from public.delivery_agents where user_id = auth.uid() and active = true;
  if v_agent is null then raise exception 'Only active delivery partners can confirm deliveries'; end if;

  select * into v_code from public.order_delivery_codes
   where code = upper(regexp_replace(coalesce(p_code, ''), '^MLV:', '', 'i')) and used_at is null
   for update;
  if not found then raise exception 'Invalid or already used code'; end if;

  select * into v_order from public.orders where id = v_code.order_id for update;
  if v_order.delivery_agent_id is distinct from v_agent then raise exception 'This order is not assigned to you'; end if;
  if v_order.payment_status is distinct from 'paid' then raise exception 'This order has not been paid'; end if;
  if v_order.delivery_status = 'delivered' then raise exception 'This order is already delivered'; end if;

  perform set_config('maelove.qr_confirm', 'on', true);
  update public.orders set delivery_status = 'delivered' where id = v_order.id;
  update public.order_delivery_codes set used_at = now(), used_by = auth.uid() where order_id = v_order.id;

  v_fee := coalesce(v_order.delivery_fee_cents, 0);
  insert into public.rider_earnings (order_id, agent_id, amount_cents, currency)
  values (v_order.id, v_agent, v_fee, coalesce(v_order.currency, 'KES'))
  on conflict (order_id) do nothing;

  return jsonb_build_object('order_id', v_order.id, 'earned_cents', v_fee, 'currency', coalesce(v_order.currency, 'KES'));
end $function$;

-- Triggers: only created if missing, so existing ones are never altered.
do $$
begin
  if not exists (select 1 from pg_trigger where tgname = 'live_sessions_touch' and not tgisinternal) then
    create trigger live_sessions_touch before update on public.live_sessions for each row execute function public.thrift_touch_updated_at();
  end if;
  if not exists (select 1 from pg_trigger where tgname = 'thrift_batches_touch' and not tgisinternal) then
    create trigger thrift_batches_touch before update on public.thrift_batches for each row execute function public.thrift_touch_updated_at();
  end if;
  if not exists (select 1 from pg_trigger where tgname = 'delivery_options_updated_at' and not tgisinternal) then
    create trigger delivery_options_updated_at before update on public.delivery_options for each row execute function public.set_updated_at();
  end if;
  if not exists (select 1 from pg_trigger where tgname = 'create_delivery_code' and not tgisinternal) then
    create trigger create_delivery_code after insert on public.orders for each row execute function public.create_delivery_code();
  end if;
  if not exists (select 1 from pg_trigger where tgname = 'guard_delivery_confirmation' and not tgisinternal) then
    create trigger guard_delivery_confirmation before update on public.orders for each row execute function public.guard_delivery_confirmation();
  end if;
  if not exists (select 1 from pg_trigger where tgname = 'trg_auto_assign_delivery' and not tgisinternal) then
    create trigger trg_auto_assign_delivery before update on public.orders for each row execute function public.auto_assign_delivery_agent();
  end if;
  if not exists (select 1 from pg_trigger where tgname = 'trg_live_claims_mark_paid' and not tgisinternal) then
    create trigger trg_live_claims_mark_paid after update on public.orders for each row execute function public.live_claims_mark_paid();
  end if;
  if not exists (select 1 from pg_trigger where tgname = 'trg_sync_delivery_status' and not tgisinternal) then
    create trigger trg_sync_delivery_status before update on public.orders for each row execute function public.sync_delivery_status_to_order_status();
  end if;
end $$;

-- Policies: only created if missing.
do $$
declare
  p record;
begin
  for p in select * from (values
    ('delivery_agents','Delivery agents can insert own record','create policy "Delivery agents can insert own record" on public.delivery_agents for insert with check (auth.uid() = user_id)'),
    ('delivery_agents','Delivery agents can update own record','create policy "Delivery agents can update own record" on public.delivery_agents for update using (auth.uid() = user_id)'),
    ('delivery_agents','Delivery agents can view own record','create policy "Delivery agents can view own record" on public.delivery_agents for select using (auth.uid() = user_id)'),
    ('delivery_options','Admins manage delivery options','create policy "Admins manage delivery options" on public.delivery_options for all using (public.has_role(auth.uid(), ''admin''::app_role)) with check (public.has_role(auth.uid(), ''admin''::app_role))'),
    ('delivery_options','Anyone can read delivery options','create policy "Anyone can read delivery options" on public.delivery_options for select using (true)'),
    ('live_claims','Admins view all claims','create policy "Admins view all claims" on public.live_claims for select using (public.has_role(auth.uid(), ''admin''::app_role))'),
    ('live_claims','Buyer reads own claims','create policy "Buyer reads own claims" on public.live_claims for select using (auth.uid() = buyer_id)'),
    ('live_claims','Seller reads claims on own sessions','create policy "Seller reads claims on own sessions" on public.live_claims for select using (exists (select 1 from public.live_sessions s where s.id = live_claims.session_id and s.owner_id = auth.uid()))'),
    ('live_sessions','Admins view all sessions','create policy "Admins view all sessions" on public.live_sessions for select using (public.has_role(auth.uid(), ''admin''::app_role))'),
    ('live_sessions','Live sessions public read','create policy "Live sessions public read" on public.live_sessions for select using (status <> ''cancelled'' or auth.uid() = owner_id)'),
    ('live_sessions','Owner can delete session','create policy "Owner can delete session" on public.live_sessions for delete using (auth.uid() = owner_id)'),
    ('live_sessions','Owner can update session','create policy "Owner can update session" on public.live_sessions for update using (auth.uid() = owner_id) with check (auth.uid() = owner_id)'),
    ('live_sessions','Thrift owner can insert session','create policy "Thrift owner can insert session" on public.live_sessions for insert with check (auth.uid() = owner_id and exists (select 1 from public.boutiques b where b.id = live_sessions.boutique_id and b.owner_id = auth.uid() and b.seller_type = ''thrift'' and b.suspended_at is null))'),
    ('order_delivery_codes','Buyers view their delivery code','create policy "Buyers view their delivery code" on public.order_delivery_codes for select to authenticated using (public.buyer_owns_order(order_id))'),
    ('thrift_batches','Admins view all batches','create policy "Admins view all batches" on public.thrift_batches for select using (public.has_role(auth.uid(), ''admin''::app_role))'),
    ('thrift_batches','Owner can delete batch','create policy "Owner can delete batch" on public.thrift_batches for delete using (auth.uid() = owner_id)'),
    ('thrift_batches','Owner can update batch','create policy "Owner can update batch" on public.thrift_batches for update using (auth.uid() = owner_id) with check (auth.uid() = owner_id)'),
    ('thrift_batches','Published batches public read','create policy "Published batches public read" on public.thrift_batches for select using (status = ''published'' or auth.uid() = owner_id)'),
    ('thrift_batches','Thrift owner can insert batch','create policy "Thrift owner can insert batch" on public.thrift_batches for insert with check (auth.uid() = owner_id and exists (select 1 from public.boutiques b where b.id = thrift_batches.boutique_id and b.owner_id = auth.uid() and b.seller_type = ''thrift'' and b.suspended_at is null))')
  ) as t(tbl, pname, ddl)
  loop
    if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = p.tbl and policyname = p.pname) then
      execute p.ddl;
    end if;
  end loop;
end $$;