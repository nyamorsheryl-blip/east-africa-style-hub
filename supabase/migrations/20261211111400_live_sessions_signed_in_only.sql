drop policy if exists "Live sessions public read" on public.live_sessions;
create policy "Live sessions signed-in read" on public.live_sessions for select to authenticated using (status <> 'cancelled' or auth.uid() = owner_id);
revoke execute on function public.live_claim_status(uuid) from public, anon;
grant execute on function public.live_claim_status(uuid) to authenticated;;
