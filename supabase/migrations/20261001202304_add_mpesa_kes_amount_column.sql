-- The order total is stored in USD cents (the app's base currency), but
-- M-Pesa charges in KES. Record the actual KES amount charged, alongside
-- the original USD-cent amount, for an honest audit trail.
alter table public.payments
  add column mpesa_amount_kes integer;
;
