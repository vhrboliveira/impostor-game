#!/usr/bin/env bash
# Keeps the server reachable only through Cloudflare. Run with sudo; safe to run again (cron).
#
# 1. Downloads Cloudflare's IP ranges and the Authenticated Origin Pulls CA.
# 2. Renders, under generated/:
#    - traefik/traefik.yml        static config (X-Forwarded-For trusted only from Cloudflare)
#    - traefik/dynamic/*.yml      routes, Cloudflare IP allow list, TLS (origin cert + mTLS)
#    - api.env                    TRUSTED_PROXIES of the API (Traefik + Cloudflare)
# 3. Allows tcp/443 in ufw only from those ranges (rules tagged "cloudflare-https").
# 4. Restarts Traefik / recreates the API when their config changed and they are running.

# Stop on any error, unset variable or failed command in a pipeline, also inside $(...).
set -euo pipefail
shopt -s inherit_errexit

# Work from deploy/, wherever the script is called from (cron included).
cd "$(dirname "$0")/.."
deploy_dir=$(pwd)

# Prints an error and stops.
die() { echo "cloudflare.sh: $*" >&2; exit 1; }

# Root and the tools it uses; ufw must already be on, or the rules would do nothing.
[[ $EUID -eq 0 ]] || die "run with sudo (it changes ufw rules)"
command -v curl >/dev/null || die "curl is missing"
command -v openssl >/dev/null || die "openssl is missing"
command -v ufw >/dev/null || die "ufw is missing"
[[ $(ufw status) == "Status: active"* ]] || die "ufw is inactive: do the firewall step of README.md first"

# Gateway of the "edge" network in compose.yml: where Traefik's requests reach the API from.
readonly edge_gateway=172.30.10.1
# Fixed addresses of the api and web containers on "edge" (compose.yml).
readonly api_addr=172.30.10.10
readonly web_addr=172.30.10.11
# Comment that marks the ufw rules managed by this script.
readonly tag=cloudflare-https

# APP_DOMAIN from .env, without sourcing it (it also holds the database password).
[[ -f .env ]] || die ".env is missing: copy .env.example"
# Last APP_DOMAIN= line, without spaces or quotes.
domain=$(sed -n 's/^APP_DOMAIN=//p' .env | tail -n 1 | tr -d '[:space:]"'"'")
# Only a plain host name goes into the Traefik rules.
[[ $domain =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || die "APP_DOMAIN in .env is not a host name: '$domain'"

# The Cloudflare Origin Certificate must be in place (README.md, step 5).
[[ -s secrets/traefik/origin.pem && -s secrets/traefik/origin.key ]] ||
  die "secrets/traefik/origin.pem and origin.key are missing (Cloudflare Origin Certificate, see README.md)"
# Both must be PEM that Traefik can load (a "-----BEGIN" line indented by the editor is not), and
# the key must belong to the certificate. Traefik only reports "failed to find any PEM data".
openssl x509 -in secrets/traefik/origin.pem -noout 2>/dev/null ||
  die "secrets/traefik/origin.pem is not a PEM certificate: it must start with -----BEGIN CERTIFICATE----- at the beginning of a line"
openssl pkey -in secrets/traefik/origin.key -noout 2>/dev/null ||
  die "secrets/traefik/origin.key is not a PEM private key: it must start with -----BEGIN PRIVATE KEY----- at the beginning of a line"
[[ $(openssl x509 -in secrets/traefik/origin.pem -noout -pubkey) == "$(openssl pkey -in secrets/traefik/origin.key -pubout)" ]] ||
  die "secrets/traefik/origin.key does not belong to secrets/traefik/origin.pem"

# Everything is rendered in a temporary folder first, deleted on exit.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Download a URL: fail on HTTP errors, retry 3 times, 30 seconds at most.
fetch() { curl -fsS --retry 3 --max-time 30 "$1"; }

# One CIDR per line; a missing trailing newline is fine. Refuses anything odd rather than
# opening the firewall to it.
ranges() {
  local url=$1 pattern=$2 min=$3 list
  # Download, drop CRs and blank lines.
  list=$(fetch "$url" | tr -d '\r' | sed '/^[[:space:]]*$/d') || die "cannot download $url"
  # Every line must look like a CIDR.
  while read -r cidr; do
    [[ $cidr =~ $pattern ]] || die "unexpected line in $url: '$cidr'"
  done <<<"$list"
  # A truncated download must not shrink the allow list.
  (($(wc -l <<<"$list") >= min)) || die "too few ranges in $url"
  echo "$list"
}

# Cloudflare's IPv4 and IPv6 ranges (at least 10 and 5), then both in one list.
v4=$(ranges https://www.cloudflare.com/ips-v4/ '^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$' 10)
v6=$(ranges https://www.cloudflare.com/ips-v6/ '^[0-9a-fA-F:]+/[0-9]{1,3}$' 5)
all=$(printf '%s\n%s\n' "$v4" "$v6")

# CA of Cloudflare's client certificate (Authenticated Origin Pulls).
fetch https://developers.cloudflare.com/ssl/static/authenticated_origin_pull_ca.pem >"$tmp/ca.pem" ||
  die "cannot download the Authenticated Origin Pulls CA"
# Must be a valid certificate, not expiring within 30 days.
openssl x509 -in "$tmp/ca.pem" -noout -checkend 2592000 >/dev/null ||
  die "the Authenticated Origin Pulls CA is invalid or expires within 30 days"

yaml_list() { # indent, then one "- value" per range
  local indent=$1
  while read -r cidr; do printf '%s- "%s"\n' "$indent" "$cidr"; done <<<"$all"
}

mkdir -p "$tmp/traefik/dynamic"

# Traefik static config: the :443 entry point, Cloudflare as the only trusted forwarder, the ping
# used by the healthcheck, and the folder of the dynamic files.
cat >"$tmp/traefik/traefik.yml" <<EOF
# Rendered by scripts/cloudflare.sh: do not edit.
global:
  checkNewVersion: false
  sendAnonymousUsage: false
  # Drops headers whose names alias another (X_Forwarded_For for X-Forwarded-For).
  aliasHeadersStrategy: delete

log:
  level: INFO
# No access log: the WebSocket URL carries the session token (?token=). The API logs every
# request without its query string.

entryPoints:
  websecure:
    address: ":443"
    http:
      tls: {}
      middlewares:
        - cloudflare-only@file
    # Keeps Cloudflare's X-Forwarded-For (the player's address) only on requests from Cloudflare.
    forwardedHeaders:
      trustedIPs:
$(yaml_list "        ")
  # Health check of the container only (traefik healthcheck --ping).
  ping:
    address: "127.0.0.1:8082"

ping:
  entryPoint: ping

providers:
  file:
    directory: /etc/traefik/dynamic
    watch: true
EOF

# Routes: /api and /ws to the API, everything else to the web app, only for APP_DOMAIN and only
# from Cloudflare's addresses.
cat >"$tmp/traefik/dynamic/routes.yml" <<EOF
# Rendered by scripts/cloudflare.sh: do not edit.
http:
  middlewares:
    # Second line of defence behind ufw: the connection itself must come from Cloudflare.
    cloudflare-only:
      ipAllowList:
        sourceRange:
$(yaml_list "          ")

  routers:
    api:
      rule: "Host(\`$domain\`) && (PathPrefix(\`/api/\`) || PathPrefix(\`/ws/\`))"
      entryPoints: [websecure]
      service: api
    web:
      rule: "Host(\`$domain\`)"
      entryPoints: [websecure]
      service: web

  services:
    api:
      loadBalancer:
        servers:
          - url: "http://$api_addr:8080"
        healthCheck:
          path: /readyz
          interval: 10s
          timeout: 3s
    web:
      loadBalancer:
        servers:
          - url: "http://$web_addr:8080"
EOF

# TLS: the Origin Certificate, unknown host names refused, and Cloudflare's client certificate
# required ('EOF' quoted: nothing is expanded in it).
cat >"$tmp/traefik/dynamic/tls.yml" <<'EOF'
# Rendered by scripts/cloudflare.sh: do not edit.
tls:
  # Listed here so sniStrict matches it (the default certificate does not count for sniStrict);
  # also the default, so Traefik never serves its own self-signed one.
  certificates:
    - certFile: /etc/traefik/origin/origin.pem
      keyFile: /etc/traefik/origin/origin.key
  stores:
    default:
      defaultCertificate:
        certFile: /etc/traefik/origin/origin.pem
        keyFile: /etc/traefik/origin/origin.key
  options:
    default:
      minVersion: VersionTLS12
      sniStrict: true
      # Authenticated Origin Pulls: only Cloudflare holds a client certificate signed by this CA.
      clientAuth:
        caFiles:
          - /etc/traefik/cloudflare-origin-pull-ca.pem
        clientAuthType: RequireAndVerifyClientCert
EOF

# The downloaded CA, mounted into Traefik.
cp "$tmp/ca.pem" "$tmp/traefik/cloudflare-origin-pull-ca.pem"

# TRUSTED_PROXIES of the API: the edge gateway (Traefik) followed by every Cloudflare range,
# comma-separated.
{
  echo "# Rendered by scripts/cloudflare.sh: do not edit."
  printf 'TRUSTED_PROXIES=%s' "$edge_gateway"
  while read -r cidr; do printf ',%s' "$cidr"; done <<<"$all"
  echo
} >"$tmp/api.env"

# Installs a rendered file when it differs; prints its name when it changed.
install_file() {
  local rel=$1 mode=$2
  local src="$tmp/$rel" dst="generated/$rel"
  # Same content: leave the file (and its timestamp) alone.
  if [[ -f $dst ]] && cmp -s "$src" "$dst"; then return; fi
  mkdir -p "$(dirname "$dst")"
  install -m "$mode" "$src" "$dst"
  echo "$rel"
}

# Install every rendered file; $changed lists the ones that changed.
changed=$(
  install_file traefik/traefik.yml 644
  install_file traefik/dynamic/routes.yml 644
  install_file traefik/dynamic/tls.yml 644
  install_file traefik/cloudflare-origin-pull-ca.pem 644
  install_file api.env 644
)

# ufw: add the current ranges first, then drop the stale ones, so 443 never closes for Cloudflare.
while read -r cidr; do
  ufw allow proto tcp from "$cidr" to any port 443 comment "$tag" >/dev/null
done <<<"$all"
# Source address of every rule tagged by this script (the field before "#")...
ufw status | awk -v tag="$tag" 'index($0, "# " tag) { for (i = 1; i <= NF; i++) if ($i == "#") print $(i - 1) }' |
  sort -u | while read -r cidr; do
    # ...deleted when it is no longer a Cloudflare range.
    grep -qxF "$cidr" <<<"$all" || {
      ufw delete allow proto tcp from "$cidr" to any port 443 >/dev/null
      echo "ufw: removed stale range $cidr"
    }
  done

# Nothing rendered changed: no restart needed.
if [[ -z $changed ]]; then
  echo "cloudflare.sh: nothing changed"
  exit 0
fi
echo "cloudflare.sh: updated:"
sed 's/^/  generated\//' <<<"$changed"

# True when the compose service is running.
running() { [[ -n $(docker compose --project-directory "$deploy_dir" ps --status running -q "$1" 2>/dev/null) ]]; }

# Routes and TLS files are reloaded by Traefik on their own; the static config, the CA (a file
# mount) and the API's environment need a restart.
if grep -qE '^traefik/(traefik\.yml|cloudflare-origin-pull-ca\.pem)$' <<<"$changed" && running traefik; then
  docker compose --project-directory "$deploy_dir" restart traefik
fi
# The API reads TRUSTED_PROXIES only at startup: recreate it (without touching its dependencies).
if grep -qx 'api.env' <<<"$changed" && running api; then
  docker compose --project-directory "$deploy_dir" up -d --no-deps api
fi
