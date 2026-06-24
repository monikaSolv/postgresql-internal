-- SCENARIO 2 — FOR SHARE deadlock
-- SESSION A: acquires RowShareLock via FOR SHARE, then tries to UPDATE.
-- FOR SHARE allows multiple readers simultaneously — both A and B get the lock.
-- When both then attempt UPDATE (which needs RowExclusiveLock), neither can
-- proceed because each is waiting for the other to release its ShareLock.
-- PostgreSQL detects the cycle and cancels one session with:
--   ERROR: deadlock detected

begin;

-- Step 1: acquire shared lock — succeeds even while Session B also holds FOR SHARE
select balance from accounts where id = 1 for share;
-- balance = 10000. Now run scenario_2_for_share_b.sql in Terminal 2.

-- Step 2 (run AFTER Session B has also done its FOR SHARE):
-- This will deadlock — Session B holds a ShareLock that blocks this UPDATE.
update accounts set balance = balance + 1000 where id = 1;

commit;
