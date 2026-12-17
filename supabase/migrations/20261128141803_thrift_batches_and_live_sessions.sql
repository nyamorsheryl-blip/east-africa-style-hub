-- Thrift batches (drops), live sessions and live claims. Additive only: new tables plus one new column on products.

create or replace function public.thrift_touch_updated_at()
returns trigger language plpgsql set search_path = public as $$
begin
  new.updated_at = now();
  return new;
end $$;

create table public.thrift_batches (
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
create index thrift_batches_boutique_idx on public.thrift_batches (boutique_id, status);
create trigger thrift_batches_touch before update on public.thrift_batches
  for each row execute function public.thrift_touch_updated_at();

alter table public.products add column batch_id uuid references public.thrift_batches(id) on delete set null;
create index products_batch_idx on public.products (batch_id) where batch_id is not null;
alter table public.products add constraint products_batch_one_of_one check (batch_id is null or stock <= 1);

create or replace function public.products_check_batch_owner()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.batch_id is not null and not exists (
    select 1 from public.thrift_batches b where b.id = new.batch_id and b.owner_id = new.owner_id
  ) then
    raise exception 'That batch does not belong to this seller';
  end if;
  return new;
end $$;
create trigger products_check_batch_owner before insert or update of batch_id on public.products
  for each row execute function public.products_check_batch_owner();

create table public.live_sessions (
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
  updated_at timestamptz not null default now()
);
create index live_sessions_status_idx on public.live_sessions (status, scheduled_for);
create index live_sessions_boutique_idx on public.live_sessions (boutique_id);
create trigger live_sessions_touch before update on public.live_sessions
  for each row execute function public.thrift_touch_updated_at();

create table public.live_claims (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references public.live_sessions(id) on delete cascade,
  product_id uuid not null references public.products(id) on delete cascade,
  buyer_id uuid not null,
  status text not null default 'held' check (status in ('held','paid','expired','cancelled')),
  expires_at timestamptz not null,
  created_at timestamptz not null default now()
);
create unique index live_claims_one_active_per_product on public.live_claims (product_id) where status in ('held','paid');
create index live_claims_buyer_idx on public.live_claims (buyer_id, status);
create index live_claims_session_idx on public.live_claims (session_id);

alter table public.thrift_batches enable row level security;
alter table public.live_sessions enable row level security;
alter table public.live_claims enable row level security;

create policy "Published batches public read" on public.thrift_batches for select
  using (status = 'published' or auth.uid() = owner_id);
create policy "Admins view all batches" on public.thrift_batches for select
  using (public.has_role(auth.uid(), 'admin'::public.app_role));
create policy "Thrift owner can insert batch" on public.thrift_batches for insert
  with check (auth.uid() = owner_id and exists (select 1 from public.boutiques b where b.id = boutique_id and b.owner_id = auth.uid() and b.seller_type = 'thrift' and b.suspended_at is null));
create policy "Owner can update batch" on public.thrift_batches for update
  using (auth.uid() = owner_id) with check (auth.uid() = owner_id);
create policy "Owner can delete batch" on public.thrift_batches for delete
  using (auth.uid() = owner_id);

create policy "Live sessions public read" on public.live_sessions for select
  using (status <> 'cancelled' or auth.uid() = owner_id);
create policy "Admins view all sessions" on public.live_sessions for select
  using (public.has_role(auth.uid(), 'admin'::public.app_role));
create policy "Thrift owner can insert session" on public.live_sessions for insert
  with check (auth.uid() = owner_id and exists (select 1 from public.boutiques b where b.id = boutique_id and b.owner_id = auth.uid() and b.seller_type = 'thrift' and b.suspended_at is null));
create policy "Owner can update session" on public.live_sessions for update
  using (auth.uid() = owner_id) with check (auth.uid() = owner_id);
create policy "Owner can delete session" on public.live_sessions for delete
  using (auth.uid() = owner_id);

-- Claims are created only by the claim function (next step); people can only read their own, sellers read claims on their sessions.
create policy "Buyer reads own claims" on public.live_claims for select
  using (auth.uid() = buyer_id);
create policy "Seller reads claims on own sessions" on public.live_claims for select
  using (exists (select 1 from public.live_sessions s where s.id = session_id and s.owner_id = auth.uid()));
create policy "Admins view all claims" on public.live_claims for select
  using (public.has_role(auth.uid(), 'admin'::public.app_role));

do $$ begin
  begin alter publication supabase_realtime add table public.live_sessions; exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.live_claims; exception when duplicate_object then null; end;
end $$;;
