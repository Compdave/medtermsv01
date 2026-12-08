-- Applied to the live project 2026-12-08.
-- RevenueCat (Play/App Store) orders have no numeric order number; they carry
-- a text store transaction id instead. LemonSqueezy orders keep order_number.
-- (The live migration also inserted a one-off audit row for a manually
-- unlocked tester account; that data insert is not repeated here.)

alter table public.orders alter column order_number drop not null;
alter table public.orders add column if not exists store_transaction_id text;
create unique index if not exists orders_store_transaction_id_key
  on public.orders (store_transaction_id) where store_transaction_id is not null;
