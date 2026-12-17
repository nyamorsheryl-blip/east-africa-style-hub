alter table public.products add column if not exists video_url text;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('product-videos', 'product-videos', true, 52428800,
        array['video/mp4','video/webm','video/quicktime'])
on conflict (id) do update
  set public = excluded.public,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

create policy "Product videos public read" on storage.objects
  for select using (bucket_id = 'product-videos');

create policy "Sellers upload own product videos" on storage.objects
  for insert with check (bucket_id = 'product-videos' and (storage.foldername(name))[1] = auth.uid()::text);

create policy "Sellers update own product videos" on storage.objects
  for update using (bucket_id = 'product-videos' and (storage.foldername(name))[1] = auth.uid()::text);

create policy "Sellers delete own product videos" on storage.objects
  for delete using (bucket_id = 'product-videos' and (storage.foldername(name))[1] = auth.uid()::text);;
