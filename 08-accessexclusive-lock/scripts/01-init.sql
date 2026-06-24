-- Creates demo table and data for the AccessExclusiveLock scenario
drop table if exists orders;

create table orders (
    id     serial primary key,
    status text    not null,
    amount numeric not null
);

-- 50k rows so queries take a visible moment
insert into orders (status, amount)
select
    case (random() * 3)::int
        when 0 then 'pending'
        when 1 then 'shipped'
        else 'delivered'
    end,
    round((random() * 1000)::numeric, 2)
from generate_series(1, 50000);
