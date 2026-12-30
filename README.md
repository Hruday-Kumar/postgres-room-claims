# Room audio claims: a lease-based work queue in Postgres

This SQL decides which worker process handles the audio of each live room in a voice practice app. It guarantees that a room has one owner at a time, and that another worker can take over if the owner dies.

It comes from a product I am building with a teammate. I worked on this part using AI coding tools. I have cut it down to stand alone; the function bodies are the same as in the product.

**Start with `claim_room_audio` in `02_room_audio_claims.sql`.** It is the core of the design.

## The problem

One server process handled both the API and all live audio, and load tests showed it running out of CPU. Moving audio into several worker processes fixes that, but raises three questions:

1. How do two workers avoid taking the same room?
2. What happens to a room when its worker crashes?
3. What if a worker only froze, then wakes up believing it still owns the room?

## How it works

| Function | Called by | What it does |
|---|---|---|
| `request_room_audio` | Server | Adds a room to the queue. Safe to repeat. |
| `claim_room_audio` | Worker | Takes the oldest waiting rooms that fit its free capacity. |
| `heartbeat_audio_worker` | Worker | Extends its leases and returns the rooms it still owns. |
| `release_room_audio` | Worker | Finishes a room, or hands it back for another worker. |
| `retire_audio_worker` | Worker | Removes itself on a clean shutdown. |

- **One owner:** `FOR UPDATE SKIP LOCKED` lets workers claim at the same moment. Each skips rows another is claiming, so they neither wait nor collide.
- **Crash recovery:** a claim is a lease with an expiry time. If heartbeats stop, the lease runs out and another worker can claim the room.
- **Frozen workers:** every claim raises `attempt_count`. Heartbeats and releases must match both the worker and that number, so an old owner is refused after a takeover.
- **One clock:** lease times come from the database, so clock differences between machines do not matter.

## Why Postgres and not a separate queue

The app already depended on Postgres, and the claim needs to check room status in the same transaction. A separate queue would add a service to run and a second copy of the room state. The cost is polling: a worker finds a new room on its next poll, not instantly.

## Known limits

- **Fencing covers the queue only.** It stops an old owner from extending or releasing a room. It does not block that worker's writes to other tables; the worker must stop itself when its lease runs out.
- **Clean hand-backs count as attempts.** After 8 claims a room is no longer handed out, even if some were normal shutdowns, and asking for it again does not reset the count.
- **A claim can briefly lock extra rows.** The PL/pgSQL loop fetches rows in batches, so another worker may skip a free room until its next poll.

## Status

The original migration is applied to the production database, but the worker feature is switched off, so it has not yet handled live traffic.

## Run it

You need Docker and a Bash shell. Use an empty database.

```sh
docker run -d --rm --name room-claims -e POSTGRES_HOST_AUTH_METHOD=trust postgres:17-alpine
sleep 5   # give Postgres time to start

for f in 01_setup.sql 02_room_audio_claims.sql 03_test.sql; do
  docker exec -i room-claims psql -h 127.0.0.1 -U postgres -v ON_ERROR_STOP=1 -q < "$f"
done
bash 04_concurrency_test.sh docker exec -i room-claims psql -h 127.0.0.1 -U postgres

docker stop room-claims
```

| File | Contents |
|---|---|
| `01_setup.sql` | A cut-down `rooms` table and the database roles |
| `02_room_audio_claims.sql` | The sample itself |
| `03_test.sql` | Capacity, expiry, fencing and permission checks |
| `04_concurrency_test.sh` | Two real sessions competing for one room |
