-- Checks the rules of the queue in one session. Any failure stops the script.
-- Everything is rolled back at the end.
\set ON_ERROR_STOP on
begin;
set local client_min_messages = notice;

insert into public.rooms (id, status) values
  ('00000000-0000-0000-0000-000000000001', 'live'),
  ('00000000-0000-0000-0000-000000000002', 'live'),
  ('00000000-0000-0000-0000-000000000003', 'waiting');

set local role service_role;

do $$
declare
  big     constant uuid := '00000000-0000-0000-0000-000000000001';
  small   constant uuid := '00000000-0000-0000-0000-000000000002';
  waiting constant uuid := '00000000-0000-0000-0000-000000000003';
  v_ids uuid[];
  v_attempt integer;
begin
  perform public.request_room_audio(big, 6);
  perform public.request_room_audio(small, 2);
  perform public.request_room_audio(waiting, 1);
  -- now() is fixed inside a transaction, so set the queue order by hand.
  update public.room_audio_claims set requested_at = now() - interval '2 seconds' where room_id = big;
  update public.room_audio_claims set requested_at = now() - interval '1 second' where room_id = small;

  select array_agg(room_id) into v_ids from public.claim_room_audio('worker-a', 4, 20);
  assert v_ids = array[small], 'a worker takes only rooms that fit';
  raise notice 'ok: a worker takes only rooms that fit its free streams';

  select array_agg(room_id) into v_ids from public.claim_room_audio('worker-b', 45, 20);
  assert v_ids = array[big], 'owned and non-live rooms are not handed out';
  raise notice 'ok: owned rooms and rooms that are not live are skipped';

  -- worker-a stalls, its lease runs out, and worker-b takes the room.
  update public.room_audio_claims set lease_expires_at = now() - interval '1 second' where room_id = small;
  select attempt_count into v_attempt from public.claim_room_audio('worker-b', 45, 20);
  assert v_attempt = 2, 'an expired room is claimed again with a higher attempt';
  raise notice 'ok: an expired lease can be claimed, and the attempt count rises';

  assert not exists (select 1 from public.heartbeat_audio_worker('worker-a', 45, 2, array[small], array[1], 20)),
    'the old owner cannot extend the lease';
  assert not public.release_room_audio(small, 'worker-a', 1, true), 'the old owner cannot release the room';
  assert exists (select 1 from public.heartbeat_audio_worker('worker-b', 45, 8, array[small], array[2], 20)),
    'the new owner can extend the lease';
  raise notice 'ok: the old owner is fenced out; the new owner keeps the room';

  -- Same worker name, old attempt: the counter alone must reject it.
  assert not public.release_room_audio(small, 'worker-b', 1, true), 'an old attempt cannot release';
  raise notice 'ok: an old attempt is refused even from the same worker';

  assert public.release_room_audio(small, 'worker-b', 2, true), 'the owner can finish the room';
  assert not exists (select 1 from public.claim_room_audio('worker-c', 45, 20)), 'a finished room is not claimed';
  raise notice 'ok: a finished room is never handed out';
end;
$$;

set local role authenticated;
do $$
begin
  perform public.claim_room_audio('intruder', 45, 20);
  raise exception 'authenticated could claim a room';
exception when insufficient_privilege then
  raise notice 'ok: ordinary users cannot call the claim function';
end;
$$;

rollback;
