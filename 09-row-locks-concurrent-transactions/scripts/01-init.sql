-- Shared setup for all three scenarios.
-- Run this once before each scenario to reset state.

drop table if exists accounts;

create table accounts (
    id      serial primary key,
    name    text    not null,
    balance numeric not null
);

insert into accounts (name, balance) values ('Alice', 10000);

-- Verify starting state — should show balance = 10000
select * from accounts;
