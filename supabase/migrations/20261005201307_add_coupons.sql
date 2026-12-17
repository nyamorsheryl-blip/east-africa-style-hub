create table public.coupons (
  id uuid primary key default gen_random_uuid(),
  seller_id uuid not null references auth.users(id) on delete cascade,
  code text not null,
  discount_type text not null check (discount_type = any (array['percentage','fixed'])),
  discount_value integer not null check (discount_value > 0),
  max_uses integer check (max_uses is null or max_uses > 0),
  used_count integer not null default 0,
  expires_at timestamptz,
  active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- Case-insensitive uniqueness per seller, so two sellers can each have their
-- own "WELCOME10" without clashing.
create unique index coupons_seller_code_idx on public.coupons (seller_id, upper(code));

alter table public.coupons enable row level security;

create policy "Sellers manage their own coupons"
  on public.coupons for all
  using (auth.uid() = seller_id)
  with check (auth.uid() = seller_id);

-- Buyers never query this table directly — validation and redemption run
-- through the two security-definer functions below, so a buyer can check
-- one exact code without being able to browse a seller's whole coupon list.

-- Read-only check: does this code apply to any of the given sellers' items
-- in the cart, right now? Percentage/fixed, expiry and usage-limit are all
-- enforced here so the client never has to be trusted on eligibility.
create or replace function public.validate_coupon(p_code text, p_seller_ids uuid[])
returns table (seller_id uuid, coupon_id uuid, discount_type text, discount_value integer)
language sql
stable
security definer
set search_path = public
as $$
  select c.seller_id, c.id, c.discount_type, c.discount_value
  from public.coupons c
  where upper(c.code) = upper(p_code)
    and c.seller_id = any (p_seller_ids)
    and c.active
    and (c.expires_at is null or c.expires_at > now())
    and (c.max_uses is null or c.used_count < c.max_uses);
$$;

-- Atomic redeem: only increments if the code is still valid at the moment of
-- redemption (guards against a race between two buyers using the last use of
-- a limited code). Called once per applied coupon at order-creation time.
create or replace function public.redeem_coupon(p_coupon_id uuid)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_updated integer;
begin
  update public.coupons
  set used_count = used_count + 1, updated_at = now()
  where id = p_coupon_id
    and active
    and (expires_at is null or expires_at > now())
    and (max_uses is null or used_count < max_uses);
  get diagnostics v_updated = row_count;
  return v_updated > 0;
end;
$$;

grant execute on function public.validate_coupon(text, uuid[]) to authenticated;
grant execute on function public.redeem_coupon(uuid) to authenticated;

-- Record what was actually applied, for order history and auditing.
alter table public.orders
  add column coupon_code text,
  add column discount_cents integer not null default 0;
;
