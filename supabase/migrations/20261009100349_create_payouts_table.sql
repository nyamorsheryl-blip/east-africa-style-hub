create table public.payouts (
  id uuid primary key default gen_random_uuid(),
  boutique_id uuid references public.boutiques(id) on delete set null,
  recipient_phone text not null,
  amount_kes integer not null check (amount_kes > 0),
  reason text,
  status text not null default 'pending'
    check (status in ('pending', 'processing', 'completed', 'failed')),
  initiated_by uuid references auth.users(id) on delete set null,
  conversation_id text,
  originator_conversation_id text unique,
  transaction_id text,
  result_code integer,
  result_desc text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index payouts_boutique_idx on public.payouts (boutique_id);
create index payouts_status_idx on public.payouts (status);

alter table public.payouts enable row level security;

-- Admins can see every payout
create policy "Admins can view all payouts"
  on public.payouts for select
  using (public.has_role(auth.uid(), 'admin'));

-- Sellers can see payouts for boutiques they own
create policy "Sellers can view their boutique payouts"
  on public.payouts for select
  using (
    exists (
      select 1 from public.boutiques b
      where b.id = payouts.boutique_id and b.owner_id = auth.uid()
    )
  );

-- No insert/update/delete policies on purpose: only Edge Functions
-- (service role) write to this table.

create trigger payouts_set_updated_at
  before update on public.payouts
  for each row execute function public.set_updated_at();;
