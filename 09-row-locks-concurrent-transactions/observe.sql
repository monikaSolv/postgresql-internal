-- Diagnostic query from the article.
-- Run in a separate terminal any time during a scenario to inspect active locks.
-- Shows which PIDs hold or are waiting for locks and what queries they are running.

select
    pl.pid,
    pl.locktype,
    pl.mode,
    pl.granted,
    pa.state,
    pa.wait_event_type,
    pa.wait_event,
    left(pa.query, 80) as query
from pg_locks pl
join pg_stat_activity pa on pa.pid = pl.pid
where pa.datname = 'postgres'
  and pa.pid <> pg_backend_pid()   -- exclude this observe session
  and pl.relation = 'accounts'::regclass
order by pl.granted desc, pl.pid;
