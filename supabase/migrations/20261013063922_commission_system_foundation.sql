-- =====================================================================
-- MaeLove commission system, Stage 1: foundation
-- Money is stored in KES minor units (cents). Rates are in basis points
-- (1000 = 10.00%). Everything is configurable, nothing is hardcoded.
-- =====================================================================

-- 1. Commission categories (editable by admins) ----------------------
create table public.commission_categories (
  id uuid primary key default gen_random_uuid(),
  slug text not null unique,
  name text not null,
  commission_bps integer not null check (commission_bps between 0 and 10000),
  sort_order integer not null default 0,
  active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

insert into public.commission_categories (slug, name, commission_bps, sort_order) values
  ('mens-clothing',        'Men''s clothing',          1000, 1),
  ('womens-clothing',      'Women''s clothing',        1000, 2),
  ('shoes-footwear',       'Shoes & footwear',         1000, 3),
  ('bags-accessories',     'Bags & accessories',       1200, 4),
  ('beauty-personal-care', 'Beauty & personal care',   1200, 5),
  ('electronics-gadgets',  'Electronics & gadgets',     500, 6),
  ('home-living',          'Home & living',            1000, 7),
  ('food-snacks',          'Food & snacks',             800, 8),
  ('books-stationery',     'Books & stationery',        800, 9),
  ('handmade-crafts',      'Handmade & crafts',        1000, 10),
  ('sports-fitness',       'Sports & fitness',         1000, 11),
  ('other',                'Other products',           1000, 12);

-- 2. Promotional rates (off by default; admin switches them on) -------
create table public.commission_promotions (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  rate_bps integer not null check (rate_bps between 0 and 10000),
  applies_to text not null check (applies_to in ('all_sellers','new_sellers','category','boutique')),
  category_id uuid references public.commission_categories(id) on delete cascade,
  boutique_id uuid references public.boutiques(id) on delete cascade,
  new_seller_days integer check (new_seller_days is null or new_seller_days > 0),
  starts_at timestamptz not null default now(),
  ends_at timestamptz,
  active boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (applies_to <> 'category' or category_id is not null),
  check (applies_to <> 'boutique' or boutique_id is not null),
  check (applies_to <> 'new_sellers' or new_seller_days is not null)
);

insert into public.commission_promotions (name, rate_bps, applies_to, new_seller_days, active)
values ('Introductory new-seller rate (5% for 30 days)', 500, 'new_sellers', 30, false);

-- 3. Link products to a commission category -----------------------------
alter table public.products
  add column if not exists commission_category_id uuid references public.commission_categories(id);

update public.products p
set commission_category_id = (
  select c.id from public.commission_categories c
  where c.slug = case
    when lower(p.category) like '%women%' then 'womens-clothing'
    when lower(p.category) like '%men%' then 'mens-clothing'
    when lower(p.category) ~ '(shoe|footwear|sneaker|sandal|boot)' then 'shoes-footwear'
    when lower(p.category) ~ '(bag|accessor|jewel)' then 'bags-accessories'
    else 'other'
  end
)
where p.commission_category_id is null;

-- 4. Platform settings (processing fee etc., set by admins) --------------
create table public.platform_settings (
  key text primary key,
  value text not null,
  description text,
  updated_at timestamptz not null default now()
);

insert into public.platform_settings (key, value, description) values
  ('payment_processing_fee_bps', '0', 'Payment processing fee in basis points. Set by admin to match the real M-Pesa charges.'),
  ('processing_fee_borne_by', 'platform', 'Who absorbs payment processing fees. Default: platform, so sellers are never double-charged.');

-- 5. Per-order-item commission records -----------------------------------
create table public.commission_records (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders(id),
  order_item_id uuid not null unique references public.order_items(id),
  boutique_id uuid references public.boutiques(id),
  seller_id uuid not null references auth.users(id),
  category_id uuid references public.commission_categories(id),
  promotion_id uuid references public.commission_promotions(id),
  rate_bps integer not null,
  gross_cents bigint not null check (gross_cents >= 0),
  commission_cents bigint not null check (commission_cents >= 0),
  seller_net_cents bigint not null,
  refunded_gross_cents bigint not null default 0 check (refunded_gross_cents >= 0),
  currency text not null default 'KES' check (currency = 'KES'),
  status text not null default 'pending'
    check (status in ('pending','finalized','reversed','partially_reversed','void')),
  finalized_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (seller_net_cents + commission_cents = gross_cents)
);
create index commission_records_seller_idx on public.commission_records (seller_id);
create index commission_records_order_idx on public.commission_records (order_id);

-- 6. Append-only ledger -----------------------------------------------------
create table public.ledger_entries (
  id uuid primary key default gen_random_uuid(),
  idempotency_key text not null unique,
  entry_type text not null,
  account text not null check (account in (
    'seller_payable','seller_payout','platform_commission',
    'delivery_payable','processing_fee','customer_refund'
  )),
  amount_cents bigint not null,
  currency text not null default 'KES' check (currency = 'KES'),
  order_id uuid references public.orders(id),
  order_item_id uuid references public.order_items(id),
  commission_record_id uuid references public.commission_records(id),
  payout_id uuid references public.payouts(id),
  boutique_id uuid references public.boutiques(id),
  seller_id uuid references auth.users(id),
  note text,
  created_by uuid references auth.users(id),
  created_at timestamptz not null default now()
);
create index ledger_entries_seller_idx on public.ledger_entries (seller_id, account);
create index ledger_entries_order_idx on public.ledger_entries (order_id);

create or replace function public.prevent_ledger_mutation()
returns trigger language plpgsql as $$
begin
  raise exception 'ledger_entries is append-only: corrections must be new entries';
end $$;

create trigger ledger_entries_no_update
  before update or delete on public.ledger_entries
  for each row execute function public.prevent_ledger_mutation();

-- 7. Single source of truth for commission math -------------------------------
create or replace function public.effective_commission(
  p_boutique_id uuid, p_category_id uuid, p_at timestamptz default now()
)
returns table (rate_bps integer, base_rate_bps integer, promotion_id uuid)
language sql stable security definer set search_path = public as $$
  with base as (
    select coalesce(
      (select commission_bps from public.commission_categories where id = p_category_id),
      (select commission_bps from public.commission_categories where slug = 'other')
    ) as bps
  ),
  promo as (
    select pr.id, pr.rate_bps
    from public.commission_promotions pr
    left join public.boutiques b on b.id = p_boutique_id
    where pr.active
      and pr.starts_at <= p_at
      and (pr.ends_at is null or pr.ends_at > p_at)
      and (
        pr.applies_to = 'all_sellers'
        or (pr.applies_to = 'category' and pr.category_id = p_category_id)
        or (pr.applies_to = 'boutique' and pr.boutique_id = p_boutique_id)
        or (pr.applies_to = 'new_sellers' and b.created_at is not null
            and p_at < b.created_at + make_interval(days => pr.new_seller_days))
      )
    order by pr.rate_bps asc, pr.created_at asc
    limit 1
  )
  select
    least((select bps from base), coalesce((select rate_bps from promo), (select bps from base)))::integer,
    (select bps from base)::integer,
    case when (select rate_bps from promo) < (select bps from base)
         then (select id from promo) end
$$;

create or replace function public.quote_commission(
  p_gross_cents bigint, p_boutique_id uuid, p_category_id uuid, p_at timestamptz default now()
)
returns table (
  rate_bps integer, base_rate_bps integer, promotion_id uuid,
  commission_cents bigint, seller_net_cents bigint
)
language sql stable security definer set search_path = public as $$
  select e.rate_bps, e.base_rate_bps, e.promotion_id,
         ((p_gross_cents * e.rate_bps + 5000) / 10000)::bigint,
         p_gross_cents - ((p_gross_cents * e.rate_bps + 5000) / 10000)::bigint
  from public.effective_commission(p_boutique_id, p_category_id, p_at) e
$$;

revoke all on function public.effective_commission(uuid, uuid, timestamptz) from public;
revoke all on function public.quote_commission(bigint, uuid, uuid, timestamptz) from public;
grant execute on function public.effective_commission(uuid, uuid, timestamptz) to authenticated, service_role;
grant execute on function public.quote_commission(bigint, uuid, uuid, timestamptz) to authenticated, service_role;

-- 8. Audit rate changes -----------------------------------------------------------
create or replace function public.log_commission_rate_change()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.commission_bps is distinct from old.commission_bps then
    insert into public.audit_log (actor_id, action, target_table, target_id, details)
    values (auth.uid(), 'update_commission_rate', 'commission_categories', new.id::text,
            jsonb_build_object('slug', new.slug, 'old_bps', old.commission_bps, 'new_bps', new.commission_bps));
  end if;
  return new;
end $$;

create trigger commission_categories_audit
  after update on public.commission_categories
  for each row execute function public.log_commission_rate_change();

create trigger commission_categories_updated_at
  before update on public.commission_categories
  for each row execute function public.set_updated_at();
create trigger commission_promotions_updated_at
  before update on public.commission_promotions
  for each row execute function public.set_updated_at();
create trigger commission_records_updated_at
  before update on public.commission_records
  for each row execute function public.set_updated_at();
create trigger platform_settings_updated_at
  before update on public.platform_settings
  for each row execute function public.set_updated_at();

-- 9. Row level security --------------------------------------------------------------
alter table public.commission_categories enable row level security;
alter table public.commission_promotions enable row level security;
alter table public.platform_settings enable row level security;
alter table public.commission_records enable row level security;
alter table public.ledger_entries enable row level security;

-- Anyone signed in can read rates (sellers must see them before listing)
create policy "Read commission categories" on public.commission_categories
  for select using (true);
create policy "Admins manage commission categories" on public.commission_categories
  for all using (public.has_role(auth.uid(), 'admin'))
  with check (public.has_role(auth.uid(), 'admin'));

create policy "Signed-in users read promotions" on public.commission_promotions
  for select to authenticated using (true);
create policy "Admins manage promotions" on public.commission_promotions
  for all using (public.has_role(auth.uid(), 'admin'))
  with check (public.has_role(auth.uid(), 'admin'));

create policy "Admins manage platform settings" on public.platform_settings
  for all using (public.has_role(auth.uid(), 'admin'))
  with check (public.has_role(auth.uid(), 'admin'));

-- Records and ledger: read-only from the app. Only server code writes.
create policy "Admins read commission records" on public.commission_records
  for select using (public.has_role(auth.uid(), 'admin'));
create policy "Sellers read own commission records" on public.commission_records
  for select using (seller_id = auth.uid());

create policy "Admins read ledger" on public.ledger_entries
  for select using (public.has_role(auth.uid(), 'admin'));
create policy "Sellers read own ledger" on public.ledger_entries
  for select using (
    seller_id = auth.uid() and account in ('seller_payable', 'seller_payout')
  );

notify pgrst, 'reload schema';;
