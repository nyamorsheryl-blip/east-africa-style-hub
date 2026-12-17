alter table public.products
  add column if not exists avg_rating numeric(2,1) not null default 0,
  add column if not exists review_count integer not null default 0;

create or replace function public.refresh_product_rating()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  target_product_id uuid;
begin
  target_product_id := coalesce(new.product_id, old.product_id);

  update public.products p
  set avg_rating = coalesce((
        select round(avg(r.rating)::numeric, 1)
        from public.reviews r
        where r.product_id = target_product_id
      ), 0),
      review_count = (
        select count(*) from public.reviews r where r.product_id = target_product_id
      )
  where p.id = target_product_id;

  return null;
end;
$$;

create trigger reviews_refresh_product_rating
after insert or update or delete on public.reviews
for each row
execute function public.refresh_product_rating();
;
