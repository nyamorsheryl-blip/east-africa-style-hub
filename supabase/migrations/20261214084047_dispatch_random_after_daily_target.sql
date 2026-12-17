-- Fewest orders first until every rider has the daily minimum (5); random among riders under the target (10);
-- once everyone has reached the target, keep assigning at random among all active riders (no cap).
create or replace function public.pick_delivery_agent() returns uuid
language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
declare
  s public.delivery_settings%rowtype;
  v_agent uuid;
  v_today date := (now() at time zone 'Africa/Nairobi')::date;
begin
  perform pg_advisory_xact_lock(hashtext('maelove.pick_delivery_agent'));
  select * into s from public.delivery_settings where id;

  select da.id into v_agent
  from public.delivery_agents da
  left join public.orders o on o.delivery_agent_id = da.id
    and o.delivery_assigned_at is not null
    and (o.delivery_assigned_at at time zone 'Africa/Nairobi')::date = v_today
    and o.status not in ('cancelled', 'failed')
  where da.active
  group by da.id
  having count(o.id) < s.rider_min_daily
  order by count(o.id) asc, random()
  limit 1;

  if v_agent is null then
    select da.id into v_agent
    from public.delivery_agents da
    left join public.orders o on o.delivery_agent_id = da.id
      and o.delivery_assigned_at is not null
      and (o.delivery_assigned_at at time zone 'Africa/Nairobi')::date = v_today
      and o.status not in ('cancelled', 'failed')
    where da.active
    group by da.id
    having count(o.id) < s.rider_max_daily
    order by random()
    limit 1;
  end if;

  if v_agent is null then
    select da.id into v_agent from public.delivery_agents da where da.active order by random() limit 1;
  end if;

  return v_agent;
end $function$;
revoke execute on function public.pick_delivery_agent() from public, anon, authenticated;;
