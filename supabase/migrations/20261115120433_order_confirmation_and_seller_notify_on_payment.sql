-- Buyer gets ONE proper "Order confirmed" notification (with items + total) when payment succeeds.
-- Sellers are told about a new order only once it is paid (not when an unpaid order is placed).
create or replace function public.notify_order_status_change()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  v_summary text;
  v_total text;
begin
  if new.payment_status = 'paid' and old.payment_status is distinct from 'paid' then
    select string_agg(quantity || ' x ' || title, ', ' order by title)
      into v_summary from order_items where order_id = new.id;
    v_total := coalesce(new.currency, 'KES') || ' ' || to_char(new.total_cents / 100.0, 'FM999,999,990.00');

    insert into notifications (user_id, type, title, body, related_order_id)
    values (
      new.buyer_id,
      'order_confirmed',
      'Order confirmed - #' || upper(left(new.id::text, 8)),
      coalesce(v_summary, 'Your items') || '. Total ' || v_total || '. We will let you know when it ships.',
      new.id
    );

    insert into notifications (user_id, type, title, body, related_order_id)
    select oi.seller_id, 'new_order', 'New order received',
           'You have a new paid order for ' || string_agg(oi.title, ', ' order by oi.title),
           new.id
    from order_items oi
    where oi.order_id = new.id and oi.seller_id is not null
    group by oi.seller_id;
  elsif new.status is distinct from old.status then
    insert into notifications (user_id, type, title, body, related_order_id)
    values (
      new.buyer_id,
      'order_status',
      'Order ' || new.status,
      'Your order is now ' || new.status,
      new.id
    );
  end if;

  if new.status is distinct from old.status and new.delivery_agent_id is not null then
    insert into notifications (user_id, type, title, body, related_order_id)
    select da.user_id, 'delivery_assigned', 'Order status update',
           'Order ' || new.id || ' is now ' || new.status, new.id
    from delivery_agents da where da.id = new.delivery_agent_id;
  end if;

  return new;
end;
$function$;

drop trigger if exists trg_notify_seller_new_order on public.order_items;;
