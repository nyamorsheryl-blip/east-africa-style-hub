-- Break the orders <-> order_items policy cycle with security-definer helpers.
create or replace function public.seller_has_item_in_order(p_order_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from order_items
    where order_id = p_order_id and seller_id = auth.uid()
  );
$$;

create or replace function public.buyer_owns_order(p_order_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from orders
    where id = p_order_id and buyer_id = auth.uid()
  );
$$;

revoke all on function public.seller_has_item_in_order(uuid) from public, anon;
revoke all on function public.buyer_owns_order(uuid) from public, anon;
grant execute on function public.seller_has_item_in_order(uuid) to authenticated;
grant execute on function public.buyer_owns_order(uuid) to authenticated;

drop policy if exists "Seller update order status for own items" on public.orders;
create policy "Seller update order status for own items"
  on public.orders for update to authenticated
  using (public.seller_has_item_in_order(id))
  with check (public.seller_has_item_in_order(id));

drop policy if exists "Order items readable by buyer or seller" on public.order_items;
create policy "Order items readable by buyer or seller"
  on public.order_items for select to authenticated
  using (auth.uid() = seller_id or public.buyer_owns_order(order_id));

drop policy if exists "Buyer can create own order items" on public.order_items;
create policy "Buyer can create own order items"
  on public.order_items for insert to authenticated
  with check (public.buyer_owns_order(order_id));;
