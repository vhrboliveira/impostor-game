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
[[ -f secrets/postgres/server.crt ]] || die "database certificates are missing: run sudo scripts/postgres-certs.sh"

# Public host name, without sourcing .env. Only a plain host name goes into the Traefik rules.
domain=$(sed -n 's/^APP_DOMAIN=//p' .env | tail -n 1 | tr -d '[:space:]"'"'")
[[ $domain =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || die "APP_DOMAIN in .env is not a host name: '$domain'"

# Folder of the shared proxy, where the route of this app is installed.
proxy_dir=$(sed -n 's/^PROXY_DIR=//p' .env | tail -n 1 | tr -d '"'"'")
proxy_dir=${proxy_dir:-/opt/proxy}
[[ -d $proxy_dir/dynamic && -w $proxy_dir/dynamic ]] ||
  die "$proxy_dir/dynamic is missing or not writable: set up the proxy first (PROXY_DIR in .env)"

# WEB_DIR from .env (last value, quotes removed), without sourcing it.
web_dir=$(sed -n 's/^WEB_DIR=//p' .env | tail -n 1 | tr -d '"'"'")
# Default: the web repository next to this one.
web_dir=${web_dir:-../../impostor-game-web}
[[ -d $web_dir/.git ]] || die "web repository not found at $web_dir (WEB_DIR in .env)"

# Fetch the latest code of both repositories, unless --no-pull.
if [[ ${1:-} != "--no-pull" ]]; then
  # --ff-only: refuses to merge if the server copy has local commits.
  git -C .. pull --ff-only
  git -C "$web_dir" pull --ff-only
fi

# TRUSTED_PROXIES of the API (generated/api.env).
scripts/trusted-proxies.sh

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

# Start the rest: migrate and seed run first, then api and web. Containers of services
# no longer in compose.yml are removed.
docker compose up -d --remove-orphans

# Install the route in the proxy, which reloads it on its own. Renamed into place, so Traefik never
# reads half a file (it ignores the .tmp name).
route="$proxy_dir/dynamic/impostor.yml"
sed "s/__APP_DOMAIN__/$domain/g" traefik.yml >"$route.tmp"
chmod 644 "$route.tmp"
mv -f "$route.tmp" "$route"

# Delete the images left untagged by the rebuild.
docker image prune -f >/dev/null

# Show the result: migrate and seed "Exited (0)", the others "Up".
docker compose ps -a
