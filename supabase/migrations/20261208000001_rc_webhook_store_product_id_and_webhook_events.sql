-- Applied to the live project 2026-12-08.
-- revenuecat-webhook maps the store product id (e.g. "teassci26a") to a quiz
-- via quiz.store_product_id, and records handled events in webhook_events.

alter table public.quiz add column if not exists store_product_id text;
update public.quiz set store_product_id = 'teassci26a' where quiz_id = 4;
update public.quiz set store_product_id = 'mt01_reichrev_02' where quiz_id = 2;
create unique index if not exists quiz_store_product_id_key
  on public.quiz (store_product_id) where store_product_id is not null;

create table if not exists public.webhook_events (
  id bigint generated always as identity primary key,
  ls_event_id text not null unique,
  event_type text,
  raw_payload jsonb,
  created_at timestamptz not null default now()
);
-- No policies: only the service_role (Edge Functions) can read or write.
alter table public.webhook_events enable row level security;
