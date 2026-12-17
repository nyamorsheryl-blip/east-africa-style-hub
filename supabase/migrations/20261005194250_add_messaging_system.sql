-- One conversation per buyer/seller pair
create table public.conversations (
  id uuid primary key default gen_random_uuid(),
  buyer_id uuid not null references auth.users(id) on delete cascade,
  seller_id uuid not null references auth.users(id) on delete cascade,
  boutique_id uuid references public.boutiques(id) on delete set null,
  last_message_at timestamptz not null default now(),
  created_at timestamptz not null default now(),
  unique (buyer_id, seller_id)
);

create index conversations_buyer_idx on public.conversations(buyer_id);
create index conversations_seller_idx on public.conversations(seller_id);

alter table public.conversations enable row level security;

create policy "Participants view their conversations"
  on public.conversations for select
  using (auth.uid() = buyer_id or auth.uid() = seller_id);

create policy "Buyer or seller can start a conversation"
  on public.conversations for insert
  with check (auth.uid() = buyer_id or auth.uid() = seller_id);

-- Messages within a conversation, with a few rich kinds matching the
-- existing chat UI: text, image, voice note, shared product, order update.
create table public.messages (
  id uuid primary key default gen_random_uuid(),
  conversation_id uuid not null references public.conversations(id) on delete cascade,
  sender_id uuid not null references auth.users(id) on delete cascade,
  kind text not null default 'text' check (kind = any (array['text','image','voice','product','order'])),
  body text,
  image_url text,
  voice_url text,
  voice_seconds integer,
  product_id uuid references public.products(id) on delete set null,
  order_id uuid references public.orders(id) on delete set null,
  read_at timestamptz,
  created_at timestamptz not null default now()
);

create index messages_conversation_idx on public.messages(conversation_id, created_at);

alter table public.messages enable row level security;

create policy "Participants view messages in their conversations"
  on public.messages for select
  using (exists (
    select 1 from public.conversations c
    where c.id = messages.conversation_id
      and (c.buyer_id = auth.uid() or c.seller_id = auth.uid())
  ));

create policy "Participants send messages in their conversations"
  on public.messages for insert
  with check (
    sender_id = auth.uid()
    and exists (
      select 1 from public.conversations c
      where c.id = messages.conversation_id
        and (c.buyer_id = auth.uid() or c.seller_id = auth.uid())
    )
  );

create policy "Participants mark messages read"
  on public.messages for update
  using (exists (
    select 1 from public.conversations c
    where c.id = messages.conversation_id
      and (c.buyer_id = auth.uid() or c.seller_id = auth.uid())
  ));

-- Keep conversations sorted by recent activity without needing a client-side
-- update (and without an UPDATE policy on conversations for regular users).
create or replace function public.touch_conversation_on_message()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  update public.conversations
  set last_message_at = new.created_at
  where id = new.conversation_id;
  return new;
end;
$$;

create trigger messages_touch_conversation
  after insert on public.messages
  for each row execute function public.touch_conversation_on_message();

-- Private bucket for chat photos and voice notes (unlike the public
-- product/profile/seller image buckets, these are only ever visible to the
-- two people in the conversation).
insert into storage.buckets (id, name, public)
values ('chat-attachments', 'chat-attachments', false);

-- Files are stored under `${conversation_id}/${filename}`; access is
-- governed by conversation participation, not by who uploaded the file.
create policy "Participants read chat attachments"
  on storage.objects for select
  using (
    bucket_id = 'chat-attachments'
    and exists (
      select 1 from public.conversations c
      where c.id::text = (storage.foldername(name))[1]
        and (c.buyer_id = auth.uid() or c.seller_id = auth.uid())
    )
  );

create policy "Participants upload chat attachments"
  on storage.objects for insert
  with check (
    bucket_id = 'chat-attachments'
    and exists (
      select 1 from public.conversations c
      where c.id::text = (storage.foldername(name))[1]
        and (c.buyer_id = auth.uid() or c.seller_id = auth.uid())
    )
  );
;
