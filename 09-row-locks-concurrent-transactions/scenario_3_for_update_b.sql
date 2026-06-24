-- SCENARIO 3 — FOR UPDATE (correct solution)
-- SESSION B: FOR UPDATE blocks until Session A commits.
-- Once unblocked, reads the updated balance (11000) — not the stale 10000.
-- Final balance will correctly be 14000.

begin;

-- Blocks here until Session A commits
select balance from accounts where id = 1 for update;
-- After Session A commits, returns 11000 (not the stale 10000)

update accounts set balance = balance + 3000 where id = 1;

commit;

-- Final balance = 14000 (correct: 10000 + 1000 + 3000)
select balance from accounts where id = 1;
