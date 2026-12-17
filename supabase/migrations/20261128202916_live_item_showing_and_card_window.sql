alter table public.live_sessions
  add column item_started_at timestamptz,
  add column card_opens_at timestamptz;

-- Server clock for the live room, so phones with wrong clocks still show correct countdowns.
create or replace function public.live_now()
returns timestamptz language sql stable set search_path = public as $fn$ select now() $fn$;

-- Seller shows an item: up to 5 minutes of showing, then the small claim card opens automatically.
create or replace function public.live_pin_item(p_session_id uuid, p_product_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $fn$
declare
  v_s public.live_sessions%rowtype;
  v_p public.products%rowtype;
begin
  select * into v_s from public.live_sessions where id = p_session_id;
  if not found or v_s.owner_id is distinct from auth.uid() then raise exception 'Only the seller can control this live'; end if;
  if v_s.status <> 'live' then raise exception 'Start the live first'; end if;
  select * into v_p from public.products where id = p_product_id and owner_id = v_s.owner_id;
  if not found then raise exception 'That item is not in your inventory'; end if;
  if v_p.stock < 1 then raise exception 'That item is already sold'; end if;

  update public.live_sessions
  set featured_product_id = p_product_id,
      item_started_at = now(),
      card_opens_at = now() + interval '5 minutes'
  where id = p_session_id;

  return jsonb_build_object('product_id', p_product_id, 'card_opens_at', now() + interval '5 minutes');
end $fn$;

-- Seller taps "Done showing": the small card opens now for 1 minute. Also used to re-open the card.
create or replace function public.live_open_card(p_session_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $fn$
declare v_s public.live_sessions%rowtype;
begin
  select * into v_s from public.live_sessions where id = p_session_id;
  if not found or v_s.owner_id is distinct from auth.uid() then raise exception 'Only the seller can control this live'; end if;
  if v_s.status <> 'live' or v_s.featured_product_id is null then raise exception 'Pick an item to show first'; end if;
  update public.live_sessions set card_opens_at = now() where id = p_session_id;
  return jsonb_build_object('card_opens_at', now());
end $fn$;

create or replace function public.live_clear_item(p_session_id uuid)
returns void language plpgsql security definer set search_path = public as $fn$
begin
  update public.live_sessions
  set featured_product_id = null, item_started_at = null, card_opens_at = null
  where id = p_session_id and owner_id = auth.uid();
end $fn$;

-- Claim: only while the small card is open (1 minute after the seller finishes showing the item).
create or replace function public.claim_live_item(p_session_id uuid, p_product_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $fn$
declare
  v_buyer uuid := auth.uid();
  v_s public.live_sessions%rowtype;
  v_p public.products%rowtype;
  v_claim public.live_claims%rowtype;
begin
  if v_buyer is null then raise exception 'Please sign in to claim items'; end if;
  perform public.release_expired_claims();

  select * into v_s from public.live_sessions where id = p_session_id;
  if not found or v_s.status <> 'live' then raise exception 'This live is not running right now'; end if;
  if v_s.featured_product_id is distinct from p_product_id or v_s.card_opens_at is null or now() < v_s.card_opens_at then
    raise exception 'The seller is still showing this item. Claim opens when the card appears';
  end if;
  if now() >= v_s.card_opens_at + interval '1 minute' then
    raise exception 'The claim window for this item has closed';
  end if;

  select * into v_p from public.products where id = p_product_id and published for update;
  if not found or v_p.owner_id <> v_s.owner_id then raise exception 'That item is not part of this live'; end if;
  if v_p.owner_id = v_buyer then raise exception 'You cannot claim your own item'; end if;
  if v_p.stock < 1 then raise exception 'Sorry, this item has already been sold'; end if;

  begin
    insert into public.live_claims (session_id, product_id, buyer_id, expires_at)
    values (p_session_id, p_product_id, v_buyer, now() + interval '10 minutes')
    returning * into v_claim;
  exception when unique_violation then
    raise exception 'Someone else just claimed this item';
  end;

  return jsonb_build_object('claim_id', v_claim.id, 'product_id', v_claim.product_id, 'expires_at', v_claim.expires_at);
end $fn$;

revoke execute on function public.live_pin_item(uuid, uuid) from public, anon;
revoke execute on function public.live_open_card(uuid) from public, anon;
revoke execute on function public.live_clear_item(uuid) from public, anon;
revoke execute on function public.claim_live_item(uuid, uuid) from public, anon;
grant execute on function public.live_pin_item(uuid, uuid) to authenticated, service_role;
grant execute on function public.live_open_card(uuid) to authenticated, service_role;
grant execute on function public.live_clear_item(uuid) to authenticated, service_role;
grant execute on function public.claim_live_item(uuid, uuid) to authenticated, service_role;
grant execute on function public.live_now() to anon, authenticated, service_role;;
