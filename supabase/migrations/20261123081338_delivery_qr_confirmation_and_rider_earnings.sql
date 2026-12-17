-- One secret delivery code per order. Only the buyer can read it (shown as a QR); riders cannot.
create table if not exists public.order_delivery_codes (
  order_id uuid primary key references public.orders(id) on delete cascade,
  code text not null unique,
  used_at timestamptz,
  used_by uuid,
  created_at timestamptz not null default now()
);
alter table public.order_delivery_codes enable row level security;
drop policy if exists "Buyers view their delivery code" on public.order_delivery_codes;
create policy "Buyers view their delivery code" on public.order_delivery_codes for select to authenticated
  using (public.buyer_owns_order(order_id));

create or replace function public.create_delivery_code()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  insert into public.order_delivery_codes (order_id, code)
  values (new.id, upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 12)))
  on conflict do nothing;
  return new;
end $$;
revoke execute on function public.create_delivery_code() from public, anon, authenticated;
drop trigger if exists create_delivery_code on public.orders;
create trigger create_delivery_code after insert on public.orders
  for each row execute function public.create_delivery_code();

-- Codes for orders that already exist
insert into public.order_delivery_codes (order_id, code)
select o.id, upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 12))
from public.orders o
on conflict do nothing;

-- What a rider earns for each confirmed delivery (paid out later via M-Pesa B2C)
create table if not exists public.rider_earnings (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null unique references public.orders(id) on delete cascade,
  agent_id uuid not null references public.delivery_agents(id),
  amount_cents int not null check (amount_cents >= 0),
  currency text not null default 'KES',
  status text not null default 'pending' check (status in ('pending', 'paid', 'failed')),
  payout_ref text,
  created_at timestamptz not null default now(),
  paid_at timestamptz
);
create index if not exists rider_earnings_agent_idx on public.rider_earnings (agent_id, created_at desc);
alter table public.rider_earnings enable row level security;
drop policy if exists "Riders view own earnings" on public.rider_earnings;
drop policy if exists "Admins view all rider earnings" on public.rider_earnings;
drop policy if exists "Admins update rider earnings" on public.rider_earnings;
create policy "Riders view own earnings" on public.rider_earnings for select to authenticated
  using (exists (select 1 from public.delivery_agents da where da.id = agent_id and da.user_id = auth.uid()));
create policy "Admins view all rider earnings" on public.rider_earnings for select to authenticated
  using (public.has_role(auth.uid(), 'admin'));
create policy "Admins update rider earnings" on public.rider_earnings for update to authenticated
  using (public.has_role(auth.uid(), 'admin')) with check (public.has_role(auth.uid(), 'admin'));

-- The rider scans the buyer's QR: this is the ONLY way a delivery can be marked delivered
create or replace function public.confirm_delivery(p_code text)
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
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
end $$;
revoke all on function public.confirm_delivery(text) from public, anon;
grant execute on function public.confirm_delivery(text) to authenticated;

-- Nobody except an admin can flip delivery_status to 'delivered' without the QR scan
create or replace function public.guard_delivery_confirmation()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.delivery_status = 'delivered' and old.delivery_status is distinct from 'delivered'
     and coalesce(current_setting('maelove.qr_confirm', true), '') <> 'on'
     and auth.uid() is not null
     and not public.has_role(auth.uid(), 'admin') then
    raise exception 'Deliveries are confirmed by scanning the customer''s QR code';
  end if;
  return new;
end $$;
revoke execute on function public.guard_delivery_confirmation() from public, anon, authenticated;
drop trigger if exists guard_delivery_confirmation on public.orders;
create trigger guard_delivery_confirmation before update of delivery_status on public.orders
  for each row execute function public.guard_delivery_confirmation();;
