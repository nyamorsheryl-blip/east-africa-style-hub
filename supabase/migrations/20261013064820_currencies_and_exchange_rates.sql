-- Multi-currency foundation. Prices stay stored as "cents" (1/100 of the
-- major unit) in the seller's own currency (products.currency). Rates are
-- units of each currency per 1 USD, so any pair converts through USD.

create table public.currencies (
  code text primary key check (code ~ '^[A-Z]{3}$'),
  name text not null,
  symbol text,
  active boolean not null default true,
  sort_order integer not null default 100
);

insert into public.currencies (code, name, symbol, sort_order) values
  ('KES', 'Kenyan Shilling',        'KSh', 1),
  ('USD', 'US Dollar',              '$',   2),
  ('EUR', 'Euro',                   '€',   3),
  ('GBP', 'British Pound',          '£',   4),
  ('UGX', 'Ugandan Shilling',       'USh', 5),
  ('TZS', 'Tanzanian Shilling',     'TSh', 6),
  ('RWF', 'Rwandan Franc',          'FRw', 7),
  ('ETB', 'Ethiopian Birr',         'Br',  8),
  ('NGN', 'Nigerian Naira',         '₦',   9),
  ('GHS', 'Ghanaian Cedi',          'GH₵', 10),
  ('ZAR', 'South African Rand',     'R',   11),
  ('AED', 'UAE Dirham',             'AED', 12),
  ('INR', 'Indian Rupee',           '₹',   13),
  ('CNY', 'Chinese Yuan',           '¥',   14),
  ('CAD', 'Canadian Dollar',        'C$',  15),
  ('AUD', 'Australian Dollar',      'A$',  16);

create table public.exchange_rates (
  currency_code text primary key references public.currencies(code),
  rate_per_usd numeric(24, 8) not null check (rate_per_usd > 0),
  source text not null default 'manual',
  updated_at timestamptz not null default now()
);

-- Starting values so nothing breaks before the first live refresh.
-- 129 is the same fallback the M-Pesa checkout already uses.
insert into public.exchange_rates (currency_code, rate_per_usd, source) values
  ('USD', 1, 'seed'),
  ('KES', 129, 'seed');

-- Customer's chosen display currency (signed-in customers)
alter table public.profiles
  add column if not exists preferred_currency text references public.currencies(code);

-- Sellers' price currency must be a supported currency
alter table public.products
  add constraint products_currency_fkey foreign key (currency) references public.currencies(code);

-- Single source of truth for conversion
create or replace function public.convert_cents(p_amount_cents bigint, p_from text, p_to text)
returns bigint
language sql stable security definer set search_path = public as $$
  select case
    when p_from = p_to then p_amount_cents
    else round(
      p_amount_cents::numeric
      * (select rate_per_usd from public.exchange_rates where currency_code = p_to)
      / (select rate_per_usd from public.exchange_rates where currency_code = p_from)
    )::bigint
  end
$$;

revoke all on function public.convert_cents(bigint, text, text) from public;
grant execute on function public.convert_cents(bigint, text, text) to anon, authenticated, service_role;

alter table public.currencies enable row level security;
alter table public.exchange_rates enable row level security;

create policy "Anyone can read currencies" on public.currencies for select using (true);
create policy "Anyone can read exchange rates" on public.exchange_rates for select using (true);
create policy "Admins manage currencies" on public.currencies for all
  using (public.has_role(auth.uid(), 'admin')) with check (public.has_role(auth.uid(), 'admin'));
create policy "Admins manage exchange rates" on public.exchange_rates for all
  using (public.has_role(auth.uid(), 'admin')) with check (public.has_role(auth.uid(), 'admin'));

notify pgrst, 'reload schema';;
