-- SCENARIO 1 — Lost Update (no locking)
-- SESSION B: reads the same stale balance of $10,000 and adds $3,000.
-- Commits AFTER Session A — overwrites Session A's update entirely.

begin;

-- Step 1: read current balance (same stale 10000 as Session A saw)
select balance from accounts where id = 1;

-- Step 2 (run AFTER Session A has committed):
update accounts set balance = 10000 + 3000 where id = 1;

commit;

-- Final balance will be 13000, not 14000 — Session A's +1000 is lost.
select balance from accounts where id = 1;
