-- The supabase_realtime publication was empty, so every postgres_changes
-- subscription in the app (cart sync, product stock/price updates, M-Pesa
-- payment confirmation) has only ever worked via polling fallbacks, never
-- live. Adding the tables that already have realtime-dependent code, plus
-- the new messaging tables.
alter publication supabase_realtime add table public.cart_items;
alter publication supabase_realtime add table public.products;
alter publication supabase_realtime add table public.orders;
alter publication supabase_realtime add table public.payments;
alter publication supabase_realtime add table public.notifications;
alter publication supabase_realtime add table public.conversations;
alter publication supabase_realtime add table public.messages;;
