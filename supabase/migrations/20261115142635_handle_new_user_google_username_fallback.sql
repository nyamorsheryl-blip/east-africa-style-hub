create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  account_type text;
  v_name text;
  v_username text;
begin
  account_type := coalesce(new.raw_user_meta_data->>'account_type', 'shopper');
  if account_type not in ('shopper', 'seller', 'both') then
    account_type := 'shopper';
  end if;

  v_name := coalesce(new.raw_user_meta_data->>'full_name', new.raw_user_meta_data->>'name');
  v_username := nullif(new.raw_user_meta_data->>'username', '');

  -- Google sign-ins have no username: derive one from the email, plus a short unique suffix
  if v_username is null then
    v_username := lower(regexp_replace(split_part(coalesce(new.email, 'user'), '@', 1), '[^a-zA-Z0-9]', '', 'g'));
    if length(v_username) < 3 then
      v_username := 'user';
    end if;
    v_username := left(v_username, 20) || substr(md5(new.id::text), 1, 4);
  end if;

  insert into public.profiles (id, full_name, username, role)
  values (new.id, v_name, v_username, account_type)
  on conflict (id) do update set
    role = excluded.role,
    updated_at = now();

  if account_type = 'seller' then
    insert into public.user_roles (user_id, role) values (new.id, 'seller')
    on conflict (user_id, role) do nothing;
  elsif account_type = 'both' then
    insert into public.user_roles (user_id, role) values (new.id, 'buyer')
    on conflict (user_id, role) do nothing;
    insert into public.user_roles (user_id, role) values (new.id, 'seller')
    on conflict (user_id, role) do nothing;
  else
    insert into public.user_roles (user_id, role) values (new.id, 'buyer')
    on conflict (user_id, role) do nothing;
  end if;

  return new;
end;
$function$;;
