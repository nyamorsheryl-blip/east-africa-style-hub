create unique index if not exists payments_mpesa_receipt_unique
  on public.payments (mpesa_receipt_number)
  where mpesa_receipt_number is not null;;
