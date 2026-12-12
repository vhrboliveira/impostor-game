#!/usr/bin/env bash
# Updates both repositories, rebuilds the images and restarts what changed. Migrations and the
# catalog seed run before the API starts. Run as the deploy user (member of the docker group).

# Stop on any error, unset variable or failed command in a pipeline.
set -euo pipefail

# Work from deploy/, wherever the script is called from.
cd "$(dirname "$0")/.."

# Prints an error and stops.
die() { echo "deploy.sh: $*" >&2; exit 1; }

# Everything the stack needs before it can start.
[[ -f .env ]] || die ".env is missing: copy .env.example"
[[ -f generated/api.env ]] || die "generated/ is missing: run sudo scripts/cloudflare.sh first"
[[ -f secrets/postgres/server.crt ]] || die "database certificates are missing: run sudo scripts/postgres-certs.sh"

# WEB_DIR from .env (last value, quotes removed), without sourcing it.
web_dir=$(sed -n 's/^WEB_DIR=//p' .env | tail -n 1 | tr -d '"'"'")
# Default: the web repository next to this one.
web_dir=${web_dir:-../../web}
[[ -d $web_dir/.git ]] || die "web repository not found at $web_dir (WEB_DIR in .env)"

# Fetch the latest code of both repositories, unless --no-pull.
if [[ ${1:-} != "--no-pull" ]]; then
  # --ff-only: refuses to merge if the server copy has local commits.
  git -C .. pull --ff-only
  git -C "$web_dir" pull --ff-only
fi

# Rebuild the server and web images (unchanged layers come from the cache).
docker compose build

# Start (or recreate) only Postgres and wait until it is healthy.
docker compose up -d --wait postgres
# Create or update the roles and grants (postgres/roles.sql) as the superuser, through the
# container's Unix socket, before migrate, seed and api log in with them.
# shellcheck disable=SC2016 # expanded inside the container
docker compose exec -T postgres sh -c 'psql -q -U "$POSTGRES_USER" -d "$POSTGRES_DB" \
  -v migrator_password="$IMPOSTOR_MIGRATOR_PASSWORD" -v app_password="$IMPOSTOR_APP_PASSWORD" \
  -f /etc/postgresql/roles.sql'

# Start the rest: migrate and seed run first, then api, web and traefik. Containers of services
# no longer in compose.yml are removed.
docker compose up -d --remove-orphans
# Delete the images left untagged by the rebuild.
docker image prune -f >/dev/null

# Show the result: migrate and seed "Exited (0)", the others "Up".
docker compose ps -a
