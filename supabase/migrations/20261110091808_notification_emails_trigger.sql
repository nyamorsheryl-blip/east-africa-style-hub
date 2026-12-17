alter table public.notifications
  add column if not exists email_status text,
  add column if not exists emailed_at timestamptz;

-- Remove the old trigger, which had a service-role key embedded in its definition.
drop trigger if exists "notify-on-new-notification" on public.notifications;

-- New trigger: sends only the notification id. The edge function re-reads
-- everything itself and refuses to send the same notification twice, so no
-- secret needs to travel with the request.
drop trigger if exists notify_email_on_notification on public.notifications;
create trigger notify_email_on_notification
after insert on public.notifications
for each row
execute function supabase_functions.http_request(
  'https://qxaymlnoqmpixlbuzyla.supabase.co/functions/v1/send-notification-email',
  'POST',
  '{"Content-type":"application/json"}',
  '{}',
  '5000'
);;
