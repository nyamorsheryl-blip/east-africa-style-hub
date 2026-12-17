create table if not exists public.support_messages (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,   -- the customer who owns this thread
  sender_id uuid not null references auth.users(id) on delete cascade,
  from_staff boolean not null default false,
  body text not null check (char_length(btrim(body)) between 1 and 2000),
  created_at timestamptz not null default now()
);
create index if not exists support_messages_thread_idx on public.support_messages (user_id, created_at);
alter table public.support_messages enable row level security;

drop policy if exists "Customers read own support thread" on public.support_messages;
drop policy if exists "Staff read all support threads" on public.support_messages;
drop policy if exists "Customers write to own support thread" on public.support_messages;
drop policy if exists "Staff reply in support threads" on public.support_messages;
create policy "Customers read own support thread" on public.support_messages for select to authenticated
  using (auth.uid() = user_id);
create policy "Staff read all support threads" on public.support_messages for select to authenticated
  using (public.has_role(auth.uid(), 'admin'));
create policy "Customers write to own support thread" on public.support_messages for insert to authenticated
  with check (auth.uid() = user_id and sender_id = auth.uid() and from_staff = false);
create policy "Staff reply in support threads" on public.support_messages for insert to authenticated
  with check (public.has_role(auth.uid(), 'admin') and sender_id = auth.uid() and from_staff = true);

-- Basic spam guard: max 10 customer messages per minute
create or replace function public.support_messages_rate_limit()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not new.from_staff and (
    select count(*) from public.support_messages
     where user_id = new.user_id and not from_staff and created_at > now() - interval '1 minute'
  ) >= 10 then
    raise exception 'Please slow down and try again in a minute';
  end if;
  return new;
end $$;
revoke execute on function public.support_messages_rate_limit() from public, anon, authenticated;
drop trigger if exists support_messages_rate_limit on public.support_messages;
create trigger support_messages_rate_limit before insert on public.support_messages
  for each row execute function public.support_messages_rate_limit();

do $$ begin
  alter publication supabase_realtime add table public.support_messages;
exception when duplicate_object then null;
end $$;;
