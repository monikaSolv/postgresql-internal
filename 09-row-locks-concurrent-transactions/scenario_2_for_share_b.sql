-- SCENARIO 2 — FOR SHARE deadlock
-- SESSION B: also acquires FOR SHARE (succeeds — ShareLocks are compatible).
-- Then tries UPDATE — deadlocks with Session A.
-- PostgreSQL will cancel this session and print: ERROR: deadlock detected

begin;

-- Step 1: acquire shared lock (compatible with Session A's FOR SHARE)
select balance from accounts where id = 1 for share;

-- Step 2 (run AFTER Session A has also done its UPDATE attempt):
-- Deadlock — Session A holds ShareLock blocking this UPDATE too.
update accounts set balance = balance + 3000 where id = 1;

commit;
