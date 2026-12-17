create or replace function public.set_review_verified_purchase()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  matched_order_item_id uuid;
begin
  select oi.id into matched_order_item_id
  from public.order_items oi
  join public.orders o on o.id = oi.order_id
  where oi.product_id = new.product_id
    and o.buyer_id = new.user_id
  order by o.created_at desc
  limit 1;

  new.verified_purchase := matched_order_item_id is not null;
  new.order_item_id := matched_order_item_id;
  new.updated_at := now();

  return new;
end;
$$;

create trigger reviews_set_verified_purchase
before insert or update on public.reviews
for each row
execute function public.set_review_verified_purchase();
;
