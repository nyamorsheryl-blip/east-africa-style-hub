-- Switch default currency from USD to KES across products and orders.
-- Tables are currently empty, so no data conversion is needed — this just
-- changes what new rows default to going forward.

alter table public.products
  alter column currency set default 'KES';

alter table public.orders
  alter column currency set default 'KES';
;
