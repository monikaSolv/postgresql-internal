-- SESSION A — root blocker
-- Simulates a slow/long-running transaction holding AccessShareLock on orders.
-- Any open transaction (even an idle SELECT) is enough to block ALTER TABLE.

begin;
select count(*) from orders;

-- !! STAY HERE — do not commit yet !!
-- Run session_b.sql and session_c.sql now, then observe.sql.
-- When done with the demo: commit;
