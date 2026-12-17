-- Track M-Pesa STK Push payment attempts, linked to orders
create table public.payments (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders(id) on delete cascade,
  buyer_id uuid not null references auth.users(id) on delete cascade,
  amount_cents integer not null check (amount_cents >= 0),
  phone text not null,
  method text not null default 'mpesa',
  status text not null default 'pending' check (status = any (array['pending','completed','failed','cancelled'])),
  merchant_request_id text,
  checkout_request_id text unique,
  mpesa_receipt_number text,
  result_desc text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index payments_order_id_idx on public.payments(order_id);
create index payments_checkout_request_id_idx on public.payments(checkout_request_id);

alter table public.orders
  add column payment_status text not null default 'unpaid' check (payment_status = any (array['unpaid','paid','failed']));

alter table public.payments enable row level security;

-- Buyers can see their own payment attempts
create policy "Buyer read own payments"
  on public.payments for select
  using (auth.uid() = buyer_id);

-- Admins can see all payments
create policy "Admins view all payments"
  on public.payments for select
  using (has_role(auth.uid(), 'admin'::app_role));

-- No direct insert/update policies for regular users: all writes happen
-- via Edge Functions using the service role key, which bypasses RLS.;
