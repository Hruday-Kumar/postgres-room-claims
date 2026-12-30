-- Room audio claims: a lease-based work queue in Postgres.
--
-- Each live room's audio is owned by one worker at a time. The server asks for
-- audio with request_room_audio; a worker takes rooms with claim_room_audio,
-- which gives each room to exactly one caller (FOR UPDATE SKIP LOCKED) and
-- sets a lease from DATABASE time.
--
-- Fencing: a claim sets worker_id and attempt_count + 1. The heartbeat and the
-- release act only where worker_id AND attempt_count both match, so a worker
-- that was paused past its lease, and whose room was taken over, learns it lost
-- the room on its next heartbeat and can no longer release or extend it.
-- attempt_count only grows.
--
-- Access: row level security is on with no policies, and only service_role may
-- call the functions. Run 01_setup.sql first.

create table if not exists public.room_audio_claims (
  room_id uuid primary key references public.rooms (id) on delete cascade,
  -- Seats counted when audio was requested: what the room costs a worker.
  streams integer not null default 1 check (streams >= 1),
  -- null = waiting for a worker.
  worker_id text,
  attempt_count integer not null default 0,
  requested_at timestamptz not null default now(),
  claimed_at timestamptz,
  heartbeat_at timestamptz,
  lease_expires_at timestamptz,
  -- Set when the room's audio is finished. A released room is never claimed.
  released_at timestamptz
);

create index if not exists room_audio_claims_open_idx
  on public.room_audio_claims (requested_at)
  where released_at is null;

alter table public.room_audio_claims enable row level security;

create table if not exists public.audio_workers (
  worker_id text primary key,
  stream_cap integer not null check (stream_cap >= 0),
  streams integer not null default 0,
  rooms integer not null default 0,
  started_at timestamptz not null default now(),
  heartbeat_at timestamptz not null default now()
);

alter table public.audio_workers enable row level security;

-- The server asks for audio for a live room. Safe to repeat: an open request
-- is left alone. A request for a room whose audio was released while the room
-- is still live (a worker gave up) opens it again.
create or replace function public.request_room_audio(p_room_id uuid, p_streams integer)
returns void
language plpgsql
security invoker
set search_path = public
as $$
begin
  insert into public.room_audio_claims (room_id, streams)
  values (p_room_id, greatest(1, coalesce(p_streams, 1)))
  on conflict (room_id) do update
    set streams = excluded.streams,
        worker_id = null,
        lease_expires_at = null,
        released_at = null,
        requested_at = now()
    where public.room_audio_claims.released_at is not null;
end;
$$;

-- A worker takes open rooms, oldest request first, while they fit in the
-- streams it has free. Open = never claimed, handed back, or lease expired.
-- A room that is no longer live is not handed out. The attempt limit
-- (8) stops a room that fails on every worker from being retried for ever.
create or replace function public.claim_room_audio(p_worker_id text, p_free_streams integer, p_lease_seconds integer)
returns table (room_id uuid, attempt_count integer, streams integer)
language plpgsql
security invoker
set search_path = public
as $$
declare
  v_left integer := coalesce(p_free_streams, 0);
  v_row record;
begin
  if p_worker_id is null or p_worker_id = '' then
    raise exception 'worker id is required';
  end if;
  if p_lease_seconds is null or p_lease_seconds < 5 or p_lease_seconds > 600 then
    raise exception 'lease seconds out of range';
  end if;

  for v_row in
    select c.room_id, c.streams
    from public.room_audio_claims c
    join public.rooms r on r.id = c.room_id
    where c.released_at is null
      and (c.worker_id is null or c.lease_expires_at < now())
      and c.attempt_count < 8
      and r.status = 'live'
    order by c.requested_at
    for update of c skip locked
  loop
    exit when v_left <= 0;
    continue when v_row.streams > v_left;
    v_left := v_left - v_row.streams;

    return query
      update public.room_audio_claims u
      set worker_id = p_worker_id,
          attempt_count = u.attempt_count + 1,
          claimed_at = now(),
          heartbeat_at = now(),
          lease_expires_at = now() + make_interval(secs => p_lease_seconds)
      where u.room_id = v_row.room_id
      returning u.room_id, u.attempt_count, u.streams;
  end loop;
end;
$$;

-- One call per worker per beat: records the worker's load and extends the
-- lease of every room it still owns. Returns the rooms it still owns; a room
-- the worker sent that is missing from the answer has been lost.
create or replace function public.heartbeat_audio_worker(
  p_worker_id text,
  p_stream_cap integer,
  p_streams integer,
  p_room_ids uuid[],
  p_attempt_counts integer[],
  p_lease_seconds integer
)
returns setof uuid
language plpgsql
security invoker
set search_path = public
as $$
begin
  if p_lease_seconds is null or p_lease_seconds < 5 or p_lease_seconds > 600 then
    raise exception 'lease seconds out of range';
  end if;
  if coalesce(array_length(p_room_ids, 1), 0) <> coalesce(array_length(p_attempt_counts, 1), 0) then
    raise exception 'room ids and attempt counts differ in length';
  end if;

  insert into public.audio_workers (worker_id, stream_cap, streams, rooms, heartbeat_at)
  values (p_worker_id, greatest(0, p_stream_cap), greatest(0, p_streams), coalesce(array_length(p_room_ids, 1), 0), now())
  on conflict (worker_id) do update
    set stream_cap = excluded.stream_cap,
        streams = excluded.streams,
        rooms = excluded.rooms,
        heartbeat_at = now();

  return query
    update public.room_audio_claims c
    set heartbeat_at = now(),
        lease_expires_at = now() + make_interval(secs => p_lease_seconds)
    from unnest(p_room_ids, p_attempt_counts) as mine (room_id, attempt_count)
    where c.room_id = mine.room_id
      and c.attempt_count = mine.attempt_count
      and c.worker_id = p_worker_id
      and c.released_at is null
    returning c.room_id;
end;
$$;

-- The owner lets go of a room. p_done = true: the audio is finished and the
-- room is never claimed again. false: hand it back for another worker (a
-- failed start, or this worker is shutting down). False when the caller no
-- longer owns the room; nothing is written then.
create or replace function public.release_room_audio(p_room_id uuid, p_worker_id text, p_attempt_count integer, p_done boolean)
returns boolean
language plpgsql
security invoker
set search_path = public
as $$
begin
  update public.room_audio_claims c
  set released_at = case when p_done then now() else null end,
      worker_id = case when p_done then c.worker_id else null end,
      lease_expires_at = null
  where c.room_id = p_room_id
    and c.worker_id = p_worker_id
    and c.attempt_count = p_attempt_count
    and c.released_at is null;
  return found;
end;
$$;

-- A worker that stops cleanly removes itself so its capacity is not counted.
create or replace function public.retire_audio_worker(p_worker_id text)
returns void
language sql
security invoker
set search_path = public
as $$
  delete from public.audio_workers where worker_id = p_worker_id;
$$;

revoke all on table public.room_audio_claims, public.audio_workers from public, anon, authenticated;
grant all on table public.room_audio_claims, public.audio_workers to service_role;

revoke all on function public.request_room_audio(uuid, integer) from public, anon, authenticated;
revoke all on function public.claim_room_audio(text, integer, integer) from public, anon, authenticated;
revoke all on function public.heartbeat_audio_worker(text, integer, integer, uuid[], integer[], integer) from public, anon, authenticated;
revoke all on function public.release_room_audio(uuid, text, integer, boolean) from public, anon, authenticated;
revoke all on function public.retire_audio_worker(text) from public, anon, authenticated;
grant execute on function public.request_room_audio(uuid, integer) to service_role;
grant execute on function public.claim_room_audio(text, integer, integer) to service_role;
grant execute on function public.heartbeat_audio_worker(text, integer, integer, uuid[], integer[], integer) to service_role;
grant execute on function public.release_room_audio(uuid, text, integer, boolean) to service_role;
grant execute on function public.retire_audio_worker(text) to service_role;
