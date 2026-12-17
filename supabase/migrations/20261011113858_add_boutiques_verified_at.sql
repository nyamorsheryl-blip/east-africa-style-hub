alter table public.boutiques
  add column if not exists verified_at timestamptz;

-- Backfill: boutiques already verified get a timestamp
update public.boutiques
  set verified_at = coalesce(updated_at, now())
  where verified = true and verified_at is null;

-- Make the API pick up the new column immediately
notify pgrst, 'reload schema';;
