# Impostor Game API

Go backend of an in-person party game: everyone plays on their own phone, in the same room. The
React PWA lives in the `impostor-game-web` repository and talks to this API over REST and one
WebSocket per room.

Where things are documented (read the relevant one before changing that area):

- Game rules (pt-BR, the source of truth for behavior): `docs/specification.md`
- REST and WebSocket contract, limits, error and close codes: `docs/protocol.md`
- Packages, room actors, lifecycle: `docs/architecture.md`
- Schema, invariants, queries: `docs/database.md`
- Why the big choices were made: `docs/adr/`
- Production stack and runbook: `deploy/README.md`

## Commands

- `make db-up` starts PostgreSQL 17 on host port **5436** (not 5432) and creates `impostor_test`.
- `make migrate-up`, `make seed`, `make dev` (hot reload) or `make run`.
- `make test` (unit, `-race -shuffle=on`), `make test-integration` (needs `make db-up`), `make lint`.
- One test: `go test -race -run TestName ./internal/room/`; one integration test:
  `go test -tags=integration -p 1 -run TestName ./internal/storage/`.
- `make migrate-create name=add_something` creates a migration pair.
- `make seed ARGS=-release` also enforces the content minimums (20 questions per theme).

Before finishing a change, run `make lint` and `make test`; run `make test-integration` when
`internal/storage`, `internal/realtime` or a migration changed.

## Language

- Code, comments, commits, docs (except `docs/specification.md`), endpoints, message types and
  error codes are English (`/api/room`, `select_theme`, `{"code":"room_not_found"}`).
- Only text shown to players is pt-BR: the catalog in `internal/content/data`. The web app
  translates the error codes.

## Rules for changes

- The server is authoritative: every game rule runs here, never on the client.
- `internal/game` and `internal/content` are pure (no I/O). `room` depends on `game` and on small
  interfaces it defines; `storage` and `realtime` implement them, so `room` never imports them.
- Room state is owned by one actor goroutine per room (`internal/room/actor.go`): change it only
  inside a command, never with locks. Write to the database first and apply to memory only when
  the write succeeded.
- Inject the clock and randomness (`room.Clock`, `game.Rand`); no package-level mutable state, no
  `init()` side effects besides registering the embedded migrations.
- `context.Context` first, wrap errors with `%w`, `errors.Is`/`errors.As`, no `panic` outside
  `main`. Log with `slog` and attributes.
- Dependencies: standard library first (ADR 0001). A new module needs a reason in the change
  description.
- Keep `docs/` and the web app's mirror (`src/realtime/protocol.ts`, `roomApi.ts`, the error
  translations) in sync with any protocol change.

## Database and migrations

- Never edit an applied migration; add a new one (`.tx.up.sql` / `.tx.down.sql`).
- No question mark character in migration SQL (bun reads it as a placeholder). Separate
  statements with a line holding only `--bun:split`.
- A migration that adds a column adds the field to its model in `internal/storage/models.go` in
  the same change, or `Returning("*")` breaks.
- Queries use the bun query builder with the models, never SQL strings. Values go as arguments
  (`Where("code = ?", code)`), never inside the expression.
- `ON CONFLICT ... DO NOTHING` with `Returning` must end in `Scan(ctx)` (a skipped row is
  `sql.ErrNoRows`); `Exec(ctx)` succeeds silently. `Count` returns `int64`.
- Enforce invariants in the schema when PostgreSQL can express them (ADR 0004), and prove each
  one with an integration test.

## Tests

- Next to the code (`foo_test.go`). Integration tests end in `_integration_test.go`, start with
  `//go:build integration` and run with `-p 1`: the helper recreates the `public` schema of
  `TEST_DATABASE_URL` for each test and refuses a database name that does not end in `_test`.
- testify (`require` for preconditions, `assert` for checks), table-driven cases, hand-written
  fakes (no mock generators). Fixtures use the models (`insert`, `tryInsert`, `count`, `exec` in
  `internal/storage/helpers_integration_test.go`).

## Security

- A player's snapshot never holds the secret of a round in which they are the impostor, who the
  impostor is before `result`, future turns, or someone else's guess options
  (`internal/room/snapshot_test.go` walks a round to prove it).
- Never log tokens, the WebSocket query string or SQL values (`LOG_LEVEL=debug` is refused with
  `APP_ENV=prod`).
- Validate every REST body and WebSocket message. Anything that takes a room code or a token is
  rate-limited, and without a valid token the answer never tells whether a room exists.
- Bound every unit of work an untrusted request can start: body size, read time, decoding cost,
  concurrency, connections per player, messages per connection.
- Uploaded photos are untrusted: dimensions checked before decoding, always re-encoded, served as
  `image/jpeg` with `nosniff`.
- The impostor and the "Pessoas da sala" subject must not be deducible from public results
  (weighted draws, guess options only for the impostor).

## Gotchas

- golangci-lint v2.15.0 must be built with Go 1.27 (`make tools`), or it cannot read the export
  data.
- Moving PostgreSQL to 18+ changes the image's volume path and needs `pg_upgrade`: keep
  `docker-compose.yml`, CI and `deploy/compose.yml` on the same major version.
- The Docker base images are pinned by digest: update the tag and the digest together.
