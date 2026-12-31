# Impostor Game API

Backend of an in-person party game played on everyone's phone. Go (standard library first),
PostgreSQL with the bun ORM, REST plus a WebSocket per room.

Contributor rules (for people and AI agents): [AGENTS.md](AGENTS.md). Game rules (Portuguese):
[docs/specification.md](docs/specification.md).

## Prerequisites

| Tool | Version | Used for |
|---|---|---|
| Go | 1.27.5 (`go.mod`); the Docker image builds with 1.27.5 | build and run |
| Docker with Compose v2 | recent | local PostgreSQL |
| make | any | task runner |
| git | any | version control |

## Step by step

### 1. Clone

```bash
git clone git@github.com:vhrboliveira/impostor-game.git
cd impostor-game
```

### 2. Download the dependencies

```bash
go mod download  # or `go mod tidy` after changing imports: commit go.mod and go.sum together
```

### 3. Configure the environment

```bash
cp .env.example .env
```

The defaults match `docker-compose.yml`. The Makefile loads `.env` (plain `KEY=value` lines).
The application itself only reads real environment variables.

### 4. Install the dev tools

```bash
make tools
```

This installs `air` (hot reload) and `golangci-lint` into `$(go env GOPATH)/bin`. Make sure that
folder is in your `PATH`.

### 5. Start PostgreSQL

```bash
make db-up
```

It waits until the database is healthy. It also creates the `impostor_test` database used by
the integration tests.

PostgreSQL is published on host port **5436** (it is 5432 inside the container), so it does not
clash with a PostgreSQL you may already run locally. `.env.example` already points to 5436.

The image is `postgres:17-alpine`, the same major version as the CI.

### 6. Run the migrations

```bash
make migrate-up
make migrate-status
```

`migrate-up` creates the bookkeeping tables by itself, so `make migrate-init` is optional.

### 7. Load the content

```bash
make seed
```

It is idempotent: run it again after changing `internal/content/data`. It only adds: to drop words
or questions removed from the files, recreate the database (`make db-reset`) and repeat steps 6 and 7.

### 8. Run the API

```bash
make dev     # hot reload: rebuilds and restarts on every .go/.json/.sql change

# or
make run     # plain run
```

Check it:

```bash
curl -i localhost:8080/healthz   # liveness
curl -i localhost:8080/readyz    # readiness (checks the database)

# Create a room (the creator is the host) and join it with its code:
curl -s -X POST localhost:8080/api/room -H 'Content-Type: application/json' \
  -d '{"playerName":"Ana","totalRounds":5}'
# {"roomCode":"K7M2P","playerId":"…","token":"…"}
curl -s -X POST localhost:8080/api/room/K7M2P/join -H 'Content-Type: application/json' \
  -d '{"playerName":"Bia"}'
```

Both return `201` with a session token. The full contract is in
[docs/protocol.md](docs/protocol.md).

A variable set in the shell wins over `.env` in make targets (`LOG_LEVEL=debug make run` logs
every SQL query; it is refused with `APP_ENV=prod`).

The web app's dev server (`pnpm dev`, port 5173) proxies `/api` and `/ws` to
`http://localhost:8080`, so run both and open `http://localhost:5173`. Open it in three browser
tabs (or a normal and a private window) to play the lobby with three players.

The WebSocket (`/ws/room/{code}?token=...`) only accepts origins listed in `ALLOWED_ORIGINS`
(default `http://localhost:5173`). To test on phones in the same Wi-Fi, run the web app with
`pnpm dev --host`, open `http://<your-computer-ip>:5173` on the phone and add that origin:

```bash
ALLOWED_ORIGINS=http://localhost:5173,http://<your-computer-ip>:5173 make dev
```

### 9. Run the tests

```bash
make test               # unit tests
make test-integration   # unit + integration tests (needs make db-up)
make cover              # coverage summary
make lint
```

## Migrations

Plain SQL files in `internal/storage/migrations`, embedded in the binary and run by
[bun's migrator](https://bun.uptrace.dev/guide/migrations.html):

```bash
make migrate-create name=add_something   # creates <timestamp>_add_something.tx.up.sql and .tx.down.sql
make migrate-up                          # applies every pending migration as one group
make migrate-down                        # rolls back the last group
```

The rules for writing them are in [AGENTS.md](AGENTS.md#database-and-migrations). In production
`migrate up` runs before the API on every deploy (`deploy/`).

Integration tests use `TEST_DATABASE_URL`. **The helper drops and recreates its `public` schema
on every test**, so the database name must end with `_test` (anything else is refused).

## Docker

```bash
make docker-build
docker run --rm -p 8080:8080 --env-file .env impostor-game:dev
```

The image contains `api`, `migrate` and `seed`. Change the entrypoint to run the others.

Inside a container `localhost` is the container itself, so a `DATABASE_URL` pointing at
`localhost:5436` will not reach the Compose database. Use `host.docker.internal:5436`
(Docker Desktop), or run the container on the Compose network.

The base images are pinned by digest in the `Dockerfile`: when bumping a tag, update its digest
too (`docker buildx imagetools inspect <image:tag>`).

## Troubleshooting

- **`air not found`**: run `make tools` and add `$(go env GOPATH)/bin` to your `PATH`.
- **`database "impostor_test" does not exist`**: the init script only runs when the volume is
  created. Run `make db-reset`, or `docker compose exec postgres createdb -U impostor impostor_test`.
- **`port 5436 is already allocated`**: another service uses that port. Change the left side of
  the mapping in `docker-compose.yml` (and the port in `DATABASE_URL` and `TEST_DATABASE_URL`).
- **`PostgreSQL 17 or newer is required, the server runs version N`**: the API, `migrate` and
  `seed` refuse older servers. Use the Compose database (`make db-up`) or upgrade yours.
- **Postgres container restarts with "in 18+, these Docker images are configured to store
  database data in a format..."**: the image was changed to 18 or newer while the volume holds
  PostgreSQL 17 data at `/var/lib/postgresql/data`. Go back to `postgres:17-alpine`, or upgrade
  the data with `pg_upgrade` and mount the volume at `/var/lib/postgresql`.
- **The room screen stays on "Conectando à sala…" and the API logs nothing for `/ws`**: the
  browser's origin is not in `ALLOWED_ORIGINS` (the handshake gets a `403`). See step 8.
- **`golangci-lint` fails with "export data version ... is greater than maximum supported" or
  "used to build golangci-lint is lower than the targeted Go version"**: the linter was built
  with an older Go. Run `make tools` to rebuild it with your Go toolchain.

## Documentation

- [AGENTS.md](AGENTS.md): rules for changing the code (also loaded by Claude Code via `CLAUDE.md`)
- [docs/specification.md](docs/specification.md): game rules (Portuguese)
- [docs/protocol.md](docs/protocol.md): REST and WebSocket contract
- [docs/architecture.md](docs/architecture.md): packages, room actors, lifecycle, known limitations
- [docs/database.md](docs/database.md): schema and constraints
- [docs/adr](docs/adr): architecture decision records
- [deploy/README.md](deploy/README.md): production deploy and operations
