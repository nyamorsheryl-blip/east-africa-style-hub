create or replace function public.reverse_commission_for_return()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  r commission_records%rowtype;
begin
  -- Reverse on approval, or on refund if approval was skipped. Records that are
  -- already reversed are skipped below, so this can never count twice.
  if new.status not in ('approved', 'refunded') or old.status is not distinct from new.status then
    return new;
  end if;

  select * into r from commission_records where order_item_id = new.order_item_id for update;
  if not found or r.status not in ('pending', 'finalized') then
    return new;
  end if;

  update commission_records
     set status = 'reversed', refunded_gross_cents = r.gross_cents
   where id = r.id;

  if r.status = 'finalized' then
    insert into ledger_entries
      (idempotency_key, entry_type, account, amount_cents, order_id, order_item_id,
       commission_record_id, boutique_id, seller_id, note)
    values
      ('return:' || new.id || ':seller_payable', 'return_reversal', 'seller_payable',
       -r.seller_net_cents, r.order_id, r.order_item_id, r.id, r.boutique_id, r.seller_id,
       'Return processed: seller earnings reversed'),
      ('return:' || new.id || ':platform_commission', 'return_reversal', 'platform_commission',
       -r.commission_cents, r.order_id, r.order_item_id, r.id, r.boutique_id, r.seller_id,
       'Return processed: commission reversed'),
      ('return:' || new.id || ':customer_refund', 'return_reversal', 'customer_refund',
       r.gross_cents, r.order_id, r.order_item_id, r.id, r.boutique_id, r.seller_id,
       'Return processed: amount to refund customer')
    on conflict (idempotency_key) do nothing;
  end if;

  return new;
end;
$$;

revoke all on function public.reverse_commission_for_return() from public, anon, authenticated;;
