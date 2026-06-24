-- SESSION B — ALTER TABLE (AccessExclusiveLock)
-- On PostgreSQL 11+, adding a nullable column with no default is a metadata-only
-- change — it completes in milliseconds once it gets the lock.
-- The problem is not the operation itself. It is the WAIT.
-- While blocked by Session A, it holds AccessExclusiveLock in the queue,
-- which conflicts with everything — so all new queries pile up behind it.
-- A 1ms ALTER TABLE can freeze your app for minutes.

alter table orders add column notes text;
