-- Sellers cannot read the orders table, so the view must not join it directly.
create or replace function public.order_is_paid(p_order_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select coalesce((select payment_status = 'paid' from orders where id = p_order_id), false);
$$;

revoke all on function public.order_is_paid(uuid) from public, anon;
grant execute on function public.order_is_paid(uuid) to authenticated;

create or replace view public.boutique_balances
with (security_invoker = true) as
with earned as (
  select cr.boutique_id,
         sum(cr.seller_net_cents) filter (where cr.status = 'finalized') as finalized_cents,
         sum(cr.seller_net_cents) filter (where cr.status = 'pending' and public.order_is_paid(cr.order_id)) as pending_cents,
         sum(cr.commission_cents) filter (where cr.status = 'finalized') as commission_cents,
         sum(cr.seller_net_cents) filter (where cr.status = 'reversed') as reversed_cents
  from commission_records cr
  group by cr.boutique_id
),
paid as (
  select boutique_id, sum(amount_kes) as paid_kes
  from payouts
  where status in ('pending', 'processing', 'completed')
  group by boutique_id
)
select coalesce(e.boutique_id, p.boutique_id)               as boutique_id,
       round(coalesce(e.finalized_cents, 0) / 100.0, 2)     as earned_kes,
       round(coalesce(e.pending_cents, 0) / 100.0, 2)       as awaiting_delivery_kes,
       round(coalesce(e.commission_cents, 0) / 100.0, 2)    as commission_kes,
       coalesce(p.paid_kes, 0)                              as paid_out_kes,
       round(coalesce(e.finalized_cents, 0) / 100.0, 2) - coalesce(p.paid_kes, 0) as owed_kes,
       round(coalesce(e.reversed_cents, 0) / 100.0, 2)      as reversed_kes
from earned e
full join paid p on p.boutique_id = e.boutique_id;

revoke all on public.boutique_balances from anon;
grant select on public.boutique_balances to authenticated;;
