#!/usr/bin/env bash
# Two real sessions compete for the same room. Worker A claims it and keeps its
# transaction open for 3 seconds; worker B claims meanwhile and must return at
# once with nothing. Pass the psql command as arguments, for example:
#   ./04_concurrency_test.sh docker exec -i room-claims psql -U postgres
set -euo pipefail
q() { "$@" -v ON_ERROR_STOP=1 -qAt; }

q "$@" <<'SQL'
truncate public.rooms cascade;
insert into public.rooms (id, status) values ('00000000-0000-0000-0000-000000000001', 'live');
select public.request_room_audio('00000000-0000-0000-0000-000000000001', 1);
SQL

out=$(mktemp)
q "$@" > "$out" <<'SQL' &
begin;
select count(*) from public.claim_room_audio('worker-a', 45, 20);
select pg_sleep(3);
commit;
SQL
sleep 1

b=$(q "$@" <<'SQL'
set statement_timeout = '1s';
select count(*) from public.claim_room_audio('worker-b', 45, 20);
SQL
)
wait $!
a=$(head -n 1 "$out"); rm -f "$out"
owner=$(q "$@" <<< "select worker_id from public.room_audio_claims;")

echo "worker A claimed: $a, worker B claimed: $b, owner: $owner"
[ "$a" = 1 ] && [ "$b" = 0 ] && [ "$owner" = worker-a ] && echo "ok: one owner, and B did not wait for A"
