# Architecture

How the server works inside. The game rules are in `specification.md`, the wire contract (limits,
error and close codes) in `protocol.md`, the schema in `database.md`.

## Packages

| Package | Responsibility |
|---|---|
| `cmd/api` | Composition root: config, database, room service and manager, router, janitor, shutdown |
| `cmd/migrate`, `cmd/seed` | CLIs for the schema and the content catalog |
| `internal/config` | Environment variables (documented in `.env.example`) to a validated `Config` |
| `internal/game` | Pure rules: turn ring, draws, vote counting, scoring. No I/O |
| `internal/content` | Embedded catalog (`data/*.json`) and its validation |
| `internal/protocol` | Wire messages: parsing and validation of client messages, the snapshot |
| `internal/room` | Create/join service, `Manager` and one actor per active room |
| `internal/realtime` | WebSocket transport: origin check, upgrade, read and write loops |
| `internal/httpapi` | REST routes, middleware, per-client rate limits |
| `internal/storage` | PostgreSQL through bun: models, repositories, seed, `migrations/`, `storagetest/` |
| `internal/janitor` | Periodic deletion of expired and empty rooms |

Dependencies point inward: `room` defines the small interfaces it needs (`Store`, `LiveStore`,
`Client`, `Clock`), and `storage` and `realtime` implement them.

```
browser -> httpapi (REST)      -> room.Service -> room.Store (storage)
browser -> realtime (WebSocket) -> room.Manager -> room actor -> game, room.LiveStore (storage)
                                                      +-> a snapshot to each connected player
```

## Creating and joining (REST)

`room.Service` validates the input, generates the room code and the session token (stored only as
its SHA-256), and calls `room.Store`. Creating writes the room, its first match and the host in one
transaction, retrying on a code collision. Joining locks the room row (`FOR UPDATE`), so concurrent
joins run one after the other and the player limit holds; a taken name is retried as "Ana 2",
"Ana 3"... `httpapi` maps the service errors to the codes of `protocol.md`.

## Room actors

Every active room is owned by one goroutine (`room/actor.go`) that runs commands one at a time, so
room state needs no locks. A command is a connection opening or closing, a player's message, a
timer, or a photo change from REST. For each one the actor applies the rules, writes the change
through `room.LiveStore` (each call bounded by 5 seconds) and sends every connected player their
own snapshot (`room/snapshot.go`, which leaves out what that player may not see).

- **Write first.** A change is applied to memory only after its write succeeded, so a failed write
  leaves the room as it was. A timer-driven transition whose write fails is retried 5 seconds later.
- **Rounds.** `room/round.go` (theme to discussion) and `room/voting.go` (voting to play again) use
  the pure rules of `game` with a per-actor random generator. One phase timer holds the round's
  deadline; timers are generation-checked and act only on the round, turn and phase they were
  armed for. A round whose match ended runs nothing more.
- **Loading.** `room.Manager` starts an actor on the first connection by loading the room from the
  database, re-arming timers from the stored deadlines (a past one fires at once). Actors are keyed
  by room code but bound to the room id, so a reused code never reaches an old actor.
- **Stopping.** An actor stops 2 minutes after its last connection, and at `expires_at` (or when
  the janitor deleted the room under it) after closing every connection with 4404. A panic in a
  command or timer is recovered: the room's connections close with 1011 and only that actor stops.
- **Occupancy.** `rooms.empty_since` follows the connections (cleared on connect, set by the last
  disconnection or an idle stop), and `cmd/api` marks every room empty at startup, since no
  WebSocket survives a restart.
- **Slow clients** never block the actor: each connection keeps only its newest unsent snapshot
  (snapshots are full state) plus a small buffer for other messages, and is closed when that fills.
- **Photos** (`room/avatar.go`, `avatar_actor.go`): the token is checked first, then the image is
  validated and re-encoded outside the actor (at most two at a time), and the actor applies the
  rule and stores it. The image lives in its own table and never travels in the snapshot, which
  carries a versioned URL instead.

## WebSocket connections

`realtime.Handler` checks the `Origin`, upgrades, and authenticates through `Manager.Connect`. Each
connection then runs a read loop (parses messages, answers `ping`, enforces the silence timeout and
the message rate) and a write loop (encodes queued messages and performs the close handshakes the
actor asks for).

## HTTP and process

- `net/http` `ServeMux` patterns. Middleware: request id, access log (path only, never the query
  string) and panic recovery; the status recorder forwards `Hijack`, `Flush` and `Unwrap` so
  upgrades work through it.
- Rate limits are keyed by `RemoteAddr`, or by `X-Forwarded-For` only from `TRUSTED_PROXIES`.
- Server timeouts (`cmd/api/server.go`): 5 s for the headers, 30 s to read and 30 s to write a
  request, 2 min idle. Hijacked WebSockets are not affected.
- `LOG_LEVEL=debug` logs every SQL query with its values, so it is refused with `APP_ENV=prod`; a
  prod `DATABASE_URL` without `sslmode=verify-full` logs a warning.
- On SIGINT/SIGTERM: close every WebSocket with 1001, stop accepting connections and wait up to 10
  seconds for requests and WebSocket handlers (`realtime.Handler.Wait`, since `Shutdown` does not
  track hijacked connections).

## Content catalog

`cmd/seed` upserts `internal/content/data` (idempotent). It never deletes: content removed from the
files only leaves when the database is recreated. `Catalog.Validate` checks slugs, kinds, lengths
and duplicates (a question text is unique in the whole catalog, so themes never share one);
`ValidateForRelease` (`make seed ARGS=-release`, also run by a test of the shipped catalog)
requires 20 questions available per theme. A question without a theme is generic for every theme
of its kind (`words` or `players`); the shipped catalog has none, because every question must make
sense for every word of its theme.

A round draws its questions at random among the ones the room used the least, so they only repeat
once the theme runs out of fresh ones. Words never repeat in a room.

## Scaling and known limitations

- A single instance. Several would need sticky routing by room code or a cross-instance channel
  (`LISTEN/NOTIFY`, supported by bun's `pgdriver`).
- Reveal confirmations ("Entendi") live in the actor's memory: a room reloaded during the reveal
  asks its players to confirm again.
- `players.last_seen_at` is set on joining only: presence lives in the actor.
- No metrics or alerts (logs only, `docker compose logs`) and no database backups (decided: rooms
  last at most 24 hours, the catalog is in the repository).
