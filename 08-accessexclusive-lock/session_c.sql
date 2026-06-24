-- SESSION C — innocent SELECT (gets stuck in queue)
-- This query does not conflict with Session A at all.
-- But it arrives AFTER Session B is already waiting for AccessExclusiveLock,
-- so PostgreSQL queues it behind Session B to prevent starvation.
-- Result: a simple SELECT hangs until Session A commits.

select id, status, amount from orders limit 5;
