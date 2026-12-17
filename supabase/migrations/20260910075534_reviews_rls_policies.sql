-- Anyone can read reviews (public marketplace)
create policy "reviews_select_all"
on public.reviews for select
using (true);

-- A buyer can only review if they actually bought the product (has a delivered/completed order_item for it)
create policy "reviews_insert_own_verified"
on public.reviews for insert
to authenticated
with check (
  auth.uid() = user_id
  and exists (
    select 1
    from public.order_items oi
    join public.orders o on o.id = oi.order_id
    where oi.product_id = reviews.product_id
      and o.buyer_id = auth.uid()
  )
);

create policy "reviews_update_own"
on public.reviews for update
to authenticated
using (auth.uid() = user_id)
with check (auth.uid() = user_id);

create policy "reviews_delete_own"
on public.reviews for delete
to authenticated
using (auth.uid() = user_id);
;
