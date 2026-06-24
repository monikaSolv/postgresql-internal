-- SCENARIO 1 — Lost Update (no locking)
-- SESSION A: reads balance, adds $1000, writes back.
-- Because there is no lock on the SELECT, Session B can read the same
-- stale balance concurrently — whichever commits last wins and the other's
-- update is silently lost.
--
-- Expected final balance : $14,000  (10000 + 1000 + 3000)
-- Actual final balance   : $13,000  (lost update — Session A's write overwritten)

begin;

-- Step 1: read current balance
select balance from accounts where id = 1;
-- Returns 10000. Now pause — run scenario_1_no_lock_b.sql in Terminal 2.

-- Step 2 (run AFTER Session B has also done its SELECT):
update accounts set balance = 10000 + 1000 where id = 1;

commit;

-- Check result
select balance from accounts where id = 1;
