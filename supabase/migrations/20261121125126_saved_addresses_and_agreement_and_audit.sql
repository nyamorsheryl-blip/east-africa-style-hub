-- Saved delivery addresses
create table if not exists public.addresses (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  label text not null default 'Home',
  full_name text not null,
  phone text not null,
  line1 text not null,
  city text not null,
  county text,
  notes text,
  is_default boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists addresses_user_idx on public.addresses (user_id);
alter table public.addresses enable row level security;

drop policy if exists "Users view own addresses" on public.addresses;
drop policy if exists "Users add own addresses" on public.addresses;
drop policy if exists "Users update own addresses" on public.addresses;
drop policy if exists "Users delete own addresses" on public.addresses;
create policy "Users view own addresses" on public.addresses for select to authenticated using (auth.uid() = user_id);
create policy "Users add own addresses" on public.addresses for insert to authenticated with check (auth.uid() = user_id);
create policy "Users update own addresses" on public.addresses for update to authenticated using (auth.uid() = user_id) with check (auth.uid() = user_id);
create policy "Users delete own addresses" on public.addresses for delete to authenticated using (auth.uid() = user_id);

-- Only one default address per user
create or replace function public.addresses_single_default()
returns trigger language plpgsql set search_path = public, pg_temp as $$
begin
  if new.is_default then
    update public.addresses set is_default = false
     where user_id = new.user_id and id <> new.id and is_default;
  end if;
  return new;
end $$;
revoke execute on function public.addresses_single_default() from public, anon, authenticated;
drop trigger if exists addresses_single_default on public.addresses;
create trigger addresses_single_default before insert or update of is_default on public.addresses
  for each row execute function public.addresses_single_default();

-- Record when a seller accepted the seller agreement
alter table public.boutiques
  add column if not exists seller_agreement_accepted_at timestamptz,
  add column if not exists seller_agreement_version text;

-- Admin suspend/reactivate now writes to the audit log
create or replace function public.admin_set_suspension(p_user uuid, p_suspend boolean, p_reason text default null)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is null or not public.has_role(auth.uid(), 'admin') then
    raise exception 'Admins only';
  end if;
  if p_user = auth.uid() then raise exception 'You cannot suspend yourself'; end if;
  update public.profiles
     set suspended_at = case when p_suspend then now() else null end,
         suspended_reason = case when p_suspend then nullif(btrim(coalesce(p_reason, '')), '') else null end
   where id = p_user;
  update public.boutiques
     set suspended_at = case when p_suspend then now() else null end
   where owner_id = p_user;
  if p_suspend then
    update public.products set published = false where owner_id = p_user and published;
  end if;
  insert into public.audit_log (actor_id, action, target_table, target_id, details)
  values (auth.uid(), case when p_suspend then 'suspend_user' else 'reactivate_user' end,
          'profiles', p_user::text, jsonb_build_object('reason', nullif(btrim(coalesce(p_reason, '')), '')));
end $$;
revoke all on function public.admin_set_suspension(uuid, boolean, text) from public, anon;
grant execute on function public.admin_set_suspension(uuid, boolean, text) to authenticated;;
