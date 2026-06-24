-- Fix: set lock_timeout so ALTER TABLE fails fast instead of queueing forever.
-- Without this, ALTER TABLE holds AccessExclusiveLock in the queue indefinitely,
-- blocking every subsequent query on the table.

-- Option 1 — fail fast if lock not acquired within 2 seconds
set lock_timeout = '2s';
alter table orders add column notes text;
-- If blocked: ERROR: canceling statement due to lock timeout
-- Your app keeps running. No pile-up.

-- Option 2 — reset (no timeout)
set lock_timeout = 0;

-- ----------------------------------------------------------------
-- Safe zero-downtime patterns to avoid AccessExclusiveLock entirely
-- ----------------------------------------------------------------

-- Adding a nullable column (no default): no table rewrite, minimal lock in PG11+
alter table orders add column notes text;

-- Adding a column with a DEFAULT: safe in PG11+ (stored as metadata, no rewrite)
-- In PG10 and below this rewrites the entire table — avoid on large tables.
alter table orders add column priority int default 0;

-- Adding NOT NULL safely (avoids full table scan holding AccessExclusiveLock):
--   Step 1: add nullable column
alter table orders add column region text;
--   Step 2: backfill in batches (no lock held during this)
update orders set region = 'us-east' where region is null;
--   Step 3: add constraint as NOT VALID (fast, no full scan)
alter table orders add constraint orders_region_not_null check (region is not null) not valid;
--   Step 4: validate (ShareUpdateExclusiveLock — does NOT block reads/writes)
alter table orders validate constraint orders_region_not_null;
