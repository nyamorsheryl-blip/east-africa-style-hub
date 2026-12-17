alter table public.boutiques
  add column if not exists seller_type text not null default 'retail'
  check (seller_type in ('thrift', 'wholesale', 'retail'));

create index if not exists boutiques_seller_type_idx on public.boutiques(seller_type);
;
