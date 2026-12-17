-- Order notifications: clearer messages for shipped / delivered / cancelled, a proper rider alert,
-- seller "payment released" alert. Every insert is wrapped so a notification problem can never block an order update.
create or replace function public.notify_order_status_change() returns trigger
language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
declare
  v_summary text;
  v_total text;
  v_short text := upper(left(new.id::text, 8));
  v_boutique text;
  v_city text;
begin
  begin
    if new.payment_status = 'paid' and old.payment_status is distinct from 'paid' then
      select string_agg(quantity || ' x ' || title, ', ' order by title)
        into v_summary from order_items where order_id = new.id;
      v_total := coalesce(new.currency, 'KES') || ' ' || to_char(new.total_cents / 100.0, 'FM999,999,990.00');

      insert into notifications (user_id, type, title, body, related_order_id)
      values (
        new.buyer_id,
        'order_confirmed',
        'Order confirmed - #' || v_short,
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
      if new.status = 'shipped' then
        insert into notifications (user_id, type, title, body, related_order_id)
        values (
          new.buyer_id, 'order_shipped', 'Your order is on its way',
          case when new.delivery_option = 'pickup'
            then 'Order #' || v_short || ' is ready for pickup at the shop. Show your QR code from the Orders page.'
            else 'Order #' || v_short || ' is on its way. Keep your delivery QR code ready on the Orders page: the rider scans it to confirm delivery.'
          end,
          new.id
        );
      elsif new.status = 'delivered' then
        insert into notifications (user_id, type, title, body, related_order_id)
        values (new.buyer_id, 'order_delivered', 'Delivered - enjoy!',
                'Order #' || v_short || ' has been delivered. Tell other shoppers what you think by leaving a review.',
                new.id);

        insert into notifications (user_id, type, title, body, related_order_id)
        select cr.seller_id, 'earnings_available', 'Payment released',
               'KES ' || to_char(sum(cr.seller_net_cents) / 100.0, 'FM999,999,990') ||
               ' from order #' || v_short || ' is now in your balance.',
               new.id
        from commission_records cr
        where cr.order_id = new.id and coalesce(cr.status, '') <> 'reversed'
        group by cr.seller_id;
      elsif new.status = 'cancelled' then
        insert into notifications (user_id, type, title, body, related_order_id)
        values (new.buyer_id, 'order_cancelled', 'Order cancelled',
                'Order #' || v_short || ' was cancelled.', new.id);

        insert into notifications (user_id, type, title, body, related_order_id)
        select oi.seller_id, 'order_cancelled', 'Order cancelled',
               'Order #' || v_short || ' was cancelled.', new.id
        from order_items oi
        where oi.order_id = new.id and oi.seller_id is not null
        group by oi.seller_id;
      else
        insert into notifications (user_id, type, title, body, related_order_id)
        values (new.buyer_id, 'order_status', 'Order ' || new.status,
                'Your order is now ' || new.status, new.id);
      end if;
    end if;

    -- Rider: told once, when the delivery is assigned to them
    if new.delivery_agent_id is not null and old.delivery_agent_id is distinct from new.delivery_agent_id then
      select b.name into v_boutique
      from order_items oi
      join products p on p.id = oi.product_id
      join boutiques b on b.id = p.boutique_id
      where oi.order_id = new.id
      limit 1;
      v_city := nullif(coalesce(new.shipping_address ->> 'city', new.shipping_address ->> 'town', new.shipping_address ->> 'area'), '');

      insert into notifications (user_id, type, title, body, related_order_id)
      select da.user_id, 'delivery_assigned', 'New delivery assigned',
             'Order #' || v_short || ': pick up from ' || coalesce(v_boutique, 'the shop') ||
             case when v_city is not null then ' and deliver to ' || v_city else '' end ||
             '. Delivery fee KES ' || to_char(coalesce(new.delivery_fee_cents, 0) / 100.0, 'FM999,999,990') || '.',
             new.id
      from delivery_agents da
      where da.id = new.delivery_agent_id;
    end if;
  exception when others then
    if current_setting('maelove.notify_debug', true) = 'on' then raise; end if;
  end;
  return new;
end;
$function$;

-- Rider: told what they earned when a delivery is confirmed
create or replace function public.notify_rider_earning() returns trigger
language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
begin
  begin
    insert into notifications (user_id, type, title, body, related_order_id)
    select da.user_id, 'delivery_earning', 'Delivery complete',
           'You earned KES ' || to_char(new.amount_cents / 100.0, 'FM999,999,990') ||
           ' for order #' || upper(left(new.order_id::text, 8)) || '.',
           new.order_id
    from delivery_agents da
    where da.id = new.agent_id;
  exception when others then
    if current_setting('maelove.notify_debug', true) = 'on' then raise; end if;
  end;
  return new;
end;
$function$;
drop trigger if exists trg_notify_rider_earning on public.rider_earnings;
create trigger trg_notify_rider_earning after insert on public.rider_earnings
  for each row execute function public.notify_rider_earning();

-- Seller: stock is running low or sold out (only when it first drops to 2 or fewer)
create or replace function public.notify_low_stock() returns trigger
language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
begin
  begin
    if new.published and new.stock is not null and new.stock <= 2
       and (old.stock is null or old.stock > 2) and new.owner_id is not null then
      insert into notifications (user_id, type, title, body)
      values (
        new.owner_id, 'low_stock',
        case when new.stock = 0 then 'Sold out' else 'Running low' end,
        new.title || ' has ' || new.stock || ' left.'
      );
    end if;
  exception when others then
    if current_setting('maelove.notify_debug', true) = 'on' then raise; end if;
  end;
  return new;
end;
$function$;
drop trigger if exists trg_notify_low_stock on public.products;
create trigger trg_notify_low_stock after update of stock on public.products
  for each row execute function public.notify_low_stock();

-- Seller: the verified badge was approved
create or replace function public.notify_verification() returns trigger
language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
begin
  begin
    if coalesce(new.verified, false) and not coalesce(old.verified, false) and new.owner_id is not null then
      insert into notifications (user_id, type, title, body)
      values (new.owner_id, 'verification_approved', 'You are verified',
              'Your shop ' || coalesce(new.name, '') || ' now has the verified badge.');
    end if;
  exception when others then
    if current_setting('maelove.notify_debug', true) = 'on' then raise; end if;
  end;
  return new;
end;
$function$;
drop trigger if exists trg_notify_verification on public.boutiques;
create trigger trg_notify_verification after update of verified on public.boutiques
  for each row execute function public.notify_verification();;
