alter table public.products
  add column if not exists condition text not null default 'new'
  check (condition in ('new', 'pre-loved', 'vintage'));

create index if not exists products_condition_idx on public.products(condition);
;
