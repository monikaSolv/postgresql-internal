-- SCENARIO 3 — FOR UPDATE (correct solution)
-- SESSION A: acquires RowExclusiveLock via FOR UPDATE.
-- Session B's FOR UPDATE will block until Session A commits.
-- Guarantees sequential access — no lost update, no deadlock.

begin;

-- Step 1: lock the row exclusively — Session B's FOR UPDATE will now wait
select balance from accounts where id = 1 for update;
-- Returns 10000. Session B is blocked here — run it now to confirm it hangs.

-- Step 2: update using the freshly locked value
update accounts set balance = balance + 1000 where id = 1;

commit;
-- Session B unblocks here and reads the updated balance (11000) before adding 3000.
