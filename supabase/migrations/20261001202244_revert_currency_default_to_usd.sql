-- Reverting the earlier reprice_to_kes migration: the app already stores
-- prices in USD cents as a base currency and converts to the shopper's
-- local currency for display via useGeoCurrency(). KES-only defaults would
-- have broken pricing for Uganda, Tanzania, Rwanda, etc.

alter table public.products
  alter column currency set default 'USD';

alter table public.orders
  alter column currency set default 'USD';
;
