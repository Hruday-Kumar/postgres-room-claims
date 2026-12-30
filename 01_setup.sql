-- The minimum the sample needs from the wider application: the API roles and a
-- cut-down rooms table. The real table has more columns. Use an empty database.
create role anon nologin;
create role authenticated nologin;
create role service_role nologin bypassrls;

create table public.rooms (
  id uuid primary key default gen_random_uuid(),
  status text not null default 'waiting' check (status in ('waiting', 'live', 'ended'))
);
grant select on public.rooms to service_role;
