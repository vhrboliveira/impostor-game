#!/usr/bin/env bash
# Renders generated/api.env: TRUSTED_PROXIES of the API (Traefik + Cloudflare), from the ranges
# downloaded by the proxy's scripts/cloudflare.sh. Recreates the API when the list changed and it is
# running. Run by deploy.sh and weekly by cron, as the deploy user.

# Stop on any error, unset variable or failed command in a pipeline.
set -euo pipefail

# Work from deploy/, wherever the script is called from (cron included).
cd "$(dirname "$0")/.."

# Prints an error and stops.
die() { echo "trusted-proxies.sh: $*" >&2; exit 1; }

# Gateway of the "edge" network in compose.yml: where Traefik's requests reach the API from.
readonly edge_gateway=172.30.10.1

[[ -f .env ]] || die ".env is missing: copy .env.example"
# PROXY_DIR from .env (last value, quotes removed), without sourcing it.
proxy_dir=$(sed -n 's/^PROXY_DIR=//p' .env | tail -n 1 | tr -d '"'"'")
ips=${proxy_dir:-/opt/proxy}/generated/cloudflare-ips.txt
[[ -s $ips ]] || die "$ips is missing: run sudo scripts/cloudflare.sh in the proxy folder first"

mkdir -p generated
[[ -w generated ]] || die "generated/ is not writable by $(id -un): sudo chown -R $(id -un) generated"

tmp=$(mktemp generated/.api.env.XXXXXX)
trap 'rm -f "$tmp"' EXIT
{
  echo "# Rendered by scripts/trusted-proxies.sh: do not edit."
  printf 'TRUSTED_PROXIES=%s' "$edge_gateway"
  while read -r cidr; do printf ',%s' "$cidr"; done <"$ips"
  echo
} >"$tmp"

if cmp -s "$tmp" generated/api.env; then exit 0; fi
chmod 644 "$tmp"
mv -f "$tmp" generated/api.env
echo "trusted-proxies.sh: updated generated/api.env"

# The API reads TRUSTED_PROXIES only at startup: recreate it (without touching its dependencies).
if [[ -n $(docker compose ps --status running -q api) ]]; then
  docker compose up -d --no-deps api
fi
