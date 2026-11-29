-- Rate limits for SMS/email sent by the public forms. Counting form rows did not
-- work: a repeat submission updates the existing row, so it was never counted.
-- Recipient and IP are stored hashed.

create table if not exists public.public_send_log (
  id bigint generated always as identity primary key,
  channel text not null check (channel in ('sms', 'email')),
  recipient_hash text not null,
  ip_hash text,
  scope_id uuid,
  created_at timestamptz not null default now()
);

create index if not exists public_send_log_recipient_idx on public.public_send_log (recipient_hash, created_at desc);
create index if not exists public_send_log_ip_idx on public.public_send_log (ip_hash, created_at desc);
create index if not exists public_send_log_scope_idx on public.public_send_log (scope_id, created_at desc);

alter table public.public_send_log enable row level security;
revoke all on public.public_send_log from anon, authenticated;
grant select, insert, delete on public.public_send_log to service_role;

-- Only the last day is ever counted; keep a month for abuse investigations.
select cron.schedule(
  'purge-public-send-log',
  '17 3 * * *',
  $$delete from public.public_send_log where created_at < now() - interval '30 days'$$
);
