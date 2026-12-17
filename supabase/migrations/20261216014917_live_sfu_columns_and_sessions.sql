alter table public.live_sessions add column if not exists sfu_session_id text;
alter table public.live_sessions add column if not exists sfu_tracks jsonb;
alter table public.live_sessions add column if not exists sfu_published_at timestamptz;

-- Which Cloudflare sessions belong to which signed-in user (only the Edge Function reads or writes this)
create table if not exists public.live_sfu_sessions (
  cf_session_id text primary key,
  live_session_id uuid not null references public.live_sessions(id) on delete cascade,
  user_id uuid not null,
  role text not null check (role in ('host', 'viewer')),
  created_at timestamptz not null default now()
);
create index if not exists live_sfu_sessions_live_idx on public.live_sfu_sessions (live_session_id, role);
alter table public.live_sfu_sessions enable row level security;

-- Let viewers hear instantly when the seller's video starts, stops or changes
do $$
begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'live_sessions'
  ) then
    alter publication supabase_realtime add table public.live_sessions;
  end if;
end $$;;
