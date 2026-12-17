-- Snapshot of rider_earnings (created directly in Supabase). Safe to re-run: only creates what is missing.

create table if not exists public.rider_earnings (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null unique references public.orders(id) on delete cascade,
  agent_id uuid not null references public.delivery_agents(id),
  amount_cents integer not null check (amount_cents >= 0),
  currency text not null default 'KES',
  status text not null default 'pending' check (status in ('pending','paid','failed')),
  paid_at timestamptz,
  payout_ref text,
  created_at timestamptz not null default now()
);
create index if not exists rider_earnings_agent_idx on public.rider_earnings (agent_id, created_at desc);

alter table public.rider_earnings enable row level security;

do $$
declare
  p record;
begin
  for p in select * from (values
    ('Admins update rider earnings','create policy "Admins update rider earnings" on public.rider_earnings for update to authenticated using (public.has_role(auth.uid(), ''admin''::app_role)) with check (public.has_role(auth.uid(), ''admin''::app_role))'),
    ('Admins view all rider earnings','create policy "Admins view all rider earnings" on public.rider_earnings for select to authenticated using (public.has_role(auth.uid(), ''admin''::app_role))'),
    ('Riders view own earnings','create policy "Riders view own earnings" on public.rider_earnings for select to authenticated using (exists (select 1 from public.delivery_agents da where da.id = rider_earnings.agent_id and da.user_id = auth.uid()))')
  ) as t(pname, ddl)
  loop
    if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'rider_earnings' and policyname = p.pname) then
      execute p.ddl;
    end if;
  end loop;
end $$;