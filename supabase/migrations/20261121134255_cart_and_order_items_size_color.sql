alter table public.cart_items
  add column if not exists size text not null default '',
  add column if not exists color text not null default '';

alter table public.order_items
  add column if not exists size text not null default '',
  add column if not exists color text not null default '';

-- New uniqueness rule (same product in a different size/colour is a separate line).
-- The old (user_id, product_id) rule stays for now so the live site keeps working.
create unique index if not exists cart_items_user_product_variant_key
  on public.cart_items (user_id, product_id, size, color);;
