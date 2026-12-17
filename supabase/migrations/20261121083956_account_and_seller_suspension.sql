alter table public.profiles
  add column if not exists suspended_at timestamptz,
  add column if not exists suspended_reason text;
alter table public.boutiques
  add column if not exists suspended_at timestamptz;

-- Only admins (or server-side code with no user session) may change suspension columns
create or replace function public.guard_suspension_columns()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
declare v_changed boolean;
begin
  if auth.uid() is null or public.has_role(auth.uid(), 'admin') then return new; end if;
  if tg_table_name = 'profiles' then
    if tg_op = 'INSERT' then
      v_changed := new.suspended_at is not null or new.suspended_reason is not null;
    else
      v_changed := new.suspended_at is distinct from old.suspended_at
                or new.suspended_reason is distinct from old.suspended_reason;
    end if;
  else
    if tg_op = 'INSERT' then
      v_changed := new.suspended_at is not null;
    else
      v_changed := new.suspended_at is distinct from old.suspended_at;
    end if;
  end if;
  if v_changed then raise exception 'Not allowed'; end if;
  return new;
end $$;

drop trigger if exists guard_profiles_suspension on public.profiles;
create trigger guard_profiles_suspension before insert or update on public.profiles
  for each row execute function public.guard_suspension_columns();
drop trigger if exists guard_boutiques_suspension on public.boutiques;
create trigger guard_boutiques_suspension before insert or update on public.boutiques
  for each row execute function public.guard_suspension_columns();

-- Suspended buyers cannot place orders
create or replace function public.block_suspended_buyer()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if exists (select 1 from public.profiles where id = new.buyer_id and suspended_at is not null) then
    raise exception 'Your account is suspended. Please contact support.';
  end if;
  return new;
end $$;
drop trigger if exists block_suspended_buyer on public.orders;
create trigger block_suspended_buyer before insert on public.orders
  for each row execute function public.block_suspended_buyer();

-- Suspended sellers cannot publish products
create or replace function public.block_suspended_seller_publish()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.published and exists (
    select 1 from public.boutiques b where b.owner_id = new.owner_id and b.suspended_at is not null
  ) then
    raise exception 'Your boutique is suspended. Please contact support.';
  end if;
  return new;
end $$;
drop trigger if exists block_suspended_seller_publish on public.products;
create trigger block_suspended_seller_publish before insert or update of published on public.products
  for each row execute function public.block_suspended_seller_publish();

-- Admin action: suspend / reactivate a user (and their boutique + listings)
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
end $$;
revoke all on function public.admin_set_suspension(uuid, boolean, text) from public, anon;
grant execute on function public.admin_set_suspension(uuid, boolean, text) to authenticated;;
