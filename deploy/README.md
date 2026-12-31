# Production deploy

The app runs in Docker on one Ubuntu VPS: the web app (nginx serving the static build), the API (Go)
and PostgreSQL. In front of it is the server's shared reverse proxy, Traefik, which has its own
repository (`proxy`, in `/opt/proxy`) and accepts connections from Cloudflare only.

```
player ──HTTPS──▶ Cloudflare ──mTLS──▶ Traefik (/opt/proxy, host network, :443)
                 ├── /api/*, /ws/*  ──▶ api  172.30.10.10:8080 ──TLS──▶ postgres (no ports)
                 └── everything else ─▶ web  172.30.10.11:8080 (nginx, static files)
```

- **One origin** (`https://impostor.vhrbo.tech`): the app at `/`, the API at `/api` and `/ws`. No CORS is
  needed; `ALLOWED_ORIGINS=https://impostor.vhrbo.tech` limits who may open a WebSocket.
- **Builds on the VPS** from the two git repositories (`impostor-game` = this repo,
  `impostor-game-web`). Migrations and the catalog seed run on every deploy, before the API starts
  (both are idempotent).
- **No backups** of the database (decided: rooms live at most 24 hours; the catalog comes from the
  repo).

## How access is restricted

The firewall, TLS and Cloudflare checks belong to the proxy (its README). In this stack:

| Layer | What it does | Where |
| --- | --- | --- |
| Docker networks | Postgres publishes no port and sits on an internal network (`db`) shared only with the API and the jobs | `compose.yml` |
| Database roles | The API and the seed use `impostor_app` (data only: no DDL, no superuser powers); only `migrate` uses `impostor_migrator`, the schema owner. The superuser has no network login | `postgres/roles.sql`, `postgres/pg_hba.conf` |
| Containers | read-only filesystems, no capabilities beyond what each needs, `no-new-privileges`; Postgres logs errors without the failed statement (bun inlines the values) | `compose.yml` |

**Real player address.** The API rate-limits per client IP. Cloudflare sends it in
`X-Forwarded-For`; Traefik keeps that header only on connections from Cloudflare
(`forwardedHeaders.trustedIPs`), and the API trusts it only from Traefik and Cloudflare
(`TRUSTED_PROXIES` in `generated/api.env`). The rest of the chain is ignored, so a forged header
from a player has no effect.

**Tokens stay out of logs.** The WebSocket URL carries the session token (`?token=`): Traefik's
access log is off, nginx's too, and the API logs paths without query strings.

## Files

| Path | In git | What |
| --- | --- | --- |
| `compose.yml` | yes | the stack |
| `.env.example` → `.env` | example only | domain, proxy folder, web repo path, database name and the three passwords |
| `postgres/pg_hba.conf` | yes | network logins only for the two roles, over TLS with a password |
| `postgres/roles.sql` | yes | the migrator and app roles and their grants (run by `deploy.sh`, idempotent) |
| `traefik.yml` | yes | route of the app, installed in the proxy by `deploy.sh` |
| `scripts/trusted-proxies.sh` | yes | Cloudflare IPs downloaded by the proxy → `TRUSTED_PROXIES` of the API (also from cron) |
| `scripts/postgres-certs.sh` | yes | private CA + server certificate for Postgres (sudo, once) |
| `scripts/deploy.sh` | yes | `git pull` both repos, build, apply `roles.sql`, `up -d`, install the route |
| `secrets/postgres/{ca.crt,server.crt,server.key}` | **no** | from `postgres-certs.sh` |
| `generated/` | **no** | from `trusted-proxies.sh` (do not edit) |

The web image is built from `../../impostor-game-web/Dockerfile` (nginx config in
`impostor-game-web/nginx/`, with the headers listed in the web README's "Hosting" section).

## 1. Proxy (once)

Set up the VPS, Docker, Cloudflare and Traefik with the README of the `proxy` repository, including
a proxied DNS record for `impostor.vhrbo.tech`. Run everything below as the same deploy user, who
must be able to write to `/opt/proxy/dynamic`.

> **HSTS.** nginx sends `Strict-Transport-Security: max-age=31536000; includeSubDomains`: it covers
> `impostor.vhrbo.tech` and names below it, not the other apps of `vhrbo.tech`.

## 2. Code

```bash
sudo install -d -o "$USER" -g "$USER" /opt/impostor
cd /opt/impostor
git clone git@github.com:vhrboliveira/impostor-game.git
git clone https://github.com/vhrboliveira/impostor-game-web.git
```

For private repositories, add a read-only **deploy key** (GitHub → repo → Settings → Deploy keys)
for each one and clone over SSH. `deploy.sh` expects the web repo at `../../impostor-game-web` from
this folder (`WEB_DIR` in `.env` changes it).

`impostor-game/docker-compose.yml` is the development database: do not run it on the VPS.

## 3. Settings

```bash
cd /opt/impostor/impostor-game/deploy
cp .env.example .env
chmod 600 .env
nano .env
```

- `APP_DOMAIN=impostor.vhrbo.tech`
- `PROXY_DIR=/opt/proxy`
- `POSTGRES_PASSWORD`, `POSTGRES_MIGRATOR_PASSWORD`, `POSTGRES_APP_PASSWORD`: three different
  values from the password manager, **letters and digits only** (they are placed inside
  `DATABASE_URL`), 32 characters or more. The first is the bootstrap superuser's, stored when the
  data volume is first created and usable only through the container's socket; the other two are
  (re)applied by every deploy.

## 4. Database certificates

Private CA; the API checks it with `sslmode=verify-full`:

```bash
sudo scripts/postgres-certs.sh
```

## 5. Deploy

```bash
scripts/deploy.sh             # git pull both repos, build, migrate, seed, start
scripts/deploy.sh --no-pull   # same, with the code already on disk
```

The first build takes a few minutes. At the end, `migrate` and `seed` show `Exited (0)` and the
other services are `Up` (`postgres` also `healthy`).

Weekly refresh of `TRUSTED_PROXIES`, after the proxy's own job (04:17); it recreates the API only
when Cloudflare's ranges changed:

```bash
sudo tee /etc/cron.d/impostor-trusted-proxies >/dev/null <<EOF
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
37 4 * * 1 $USER /opt/impostor/impostor-game/deploy/scripts/trusted-proxies.sh 2>&1 | logger -t impostor-trusted-proxies
EOF
```

## 6. Check

From your computer:

```bash
curl -sI https://impostor.vhrbo.tech | grep -iE '^(HTTP|server|strict-transport|content-security)'
# HTTP/2 200, server: cloudflare, the HSTS and CSP headers

curl -s -X POST https://impostor.vhrbo.tech/api/room -H 'Content-Type: application/json' -d '{}'
# a JSON error from the API (it was reached)

curl -skI --max-time 5 --resolve impostor.vhrbo.tech:443:<VPS_IP> https://impostor.vhrbo.tech
# times out: the server cannot be reached without Cloudflare
```

On the VPS:

```bash
curl -skI --resolve impostor.vhrbo.tech:443:127.0.0.1 https://impostor.vhrbo.tech
# fails in the TLS handshake (certificate required): only Cloudflare holds the client certificate

sudo ss -tlnp   # besides 127.0.0.x: only sshd (22) and traefik (443)

cd /opt/impostor/impostor-game/deploy && docker compose logs --tail 20 api
# "client" in the request logs is the real public IP of whoever played, not a Cloudflare address
```

Then play a short match with two or three phones (including one on mobile data).

## Operations

Run from `/opt/impostor/impostor-game/deploy`.

| Task | Command |
| --- | --- |
| Update after a push | `scripts/deploy.sh` |
| Status | `docker compose ps -a` |
| Logs | `docker compose logs -f api` (also `web`, `postgres`); Traefik: from `/opt/proxy` |
| Restart one service | `docker compose restart api` |
| Stop everything | `docker compose down` (keeps the database volume and the other apps) |
| Migration status | `docker compose run --rm migrate status` |
| Roll back the last migration group | `docker compose run --rm migrate down` |
| Database shell (superuser) | `docker compose exec postgres psql -U impostor -d impostor` |

A deploy restarts the API for a few seconds: open WebSockets close and the apps reconnect on their
own; rooms are in the database.

**Change a database password.** For `POSTGRES_MIGRATOR_PASSWORD` or `POSTGRES_APP_PASSWORD`:
change it in `.env` and run `scripts/deploy.sh --no-pull` (it sets the new password before
recreating the containers). The superuser's has no network login; to change it anyway, run
`\password impostor` in the database shell and update `.env`.

**Renew the database certificates** (valid 10 years):
`sudo scripts/postgres-certs.sh --force && docker compose up -d --force-recreate postgres api`.

**Moving an existing server to the database roles** (once, from a stack where the API connected
as the superuser): add `POSTGRES_MIGRATOR_PASSWORD` and `POSTGRES_APP_PASSWORD` to `.env`, run
`sudo chmod 711 secrets secrets/postgres`, then `scripts/deploy.sh`. `roles.sql` creates the roles
and hands every existing table to the migrator; the data stays.

**Moving an existing server to the shared proxy** (once, from a stack where Traefik was in this
compose project and the app at `vhrbo.tech`). The site is down only between steps 4 and 5:

```bash
# 0. Cloudflare: add the proxied A record of impostor.vhrbo.tech.
# 1. Proxy: clone it (its README, step 3), reuse the Origin Certificate, render the config.
cd /opt/proxy
sudo install -d -m 700 secrets
sudo cp -a /opt/impostor/impostor-game/deploy/secrets/traefik secrets/
sudo rm /etc/cron.d/impostor-cloudflare
sudo scripts/cloudflare.sh
docker compose create          # created, not started: the old Traefik still holds :443

# 2. This repository: new files, then the folder that used to belong to root.
cd /opt/impostor/impostor-game && git pull --ff-only && cd deploy
sudo chown -R "$USER" generated

# 3. Domain.
sed -i 's/^APP_DOMAIN=.*/APP_DOMAIN=impostor.vhrbo.tech/' .env
grep -q '^PROXY_DIR=' .env || printf '\nPROXY_DIR=/opt/proxy\n' >>.env

# 4. Deploy: removes the old Traefik container and installs the route.
scripts/deploy.sh

# 5. Start the new one.
cd /opt/proxy && docker compose up -d --wait
```

Then add both cron files (step 5 here and in the proxy's README), run the checks of step 6 and
delete the leftovers: `sudo rm -r secrets/traefik generated/traefik`, from this folder. The database
stays, but the session of each player is stored in the browser per domain: whoever was in a room at
`vhrbo.tech` has to join again, and installed PWAs must be reinstalled from the new address.

**Wipe the database** (all rooms and the catalog; the next deploy seeds it again):
`docker compose down -v`. This cannot be undone.

## Troubleshooting

| Symptom | Likely cause |
| --- | --- |
| Cloudflare 52x, or 403/404 from Traefik | See the proxy's README. A 404 on every path: `deploy.sh` did not install `/opt/proxy/dynamic/impostor.yml`. |
| 503 on `/api` | The API failed its readiness check: `docker compose logs api` (usually the database). |
| WebSocket closes at once | `ALLOWED_ORIGINS` does not match the address in the browser (`APP_DOMAIN` in `.env`). |
| Every player shows the same IP / rate limits hit for everyone | `generated/api.env` is missing Cloudflare's ranges (`scripts/trusted-proxies.sh`), or the edge network's gateway is not `172.30.10.1`. |
| `migrate`, `seed` or `api` fail with "password authentication failed" or "permission denied" | `roles.sql` did not run with the current `.env` (run `scripts/deploy.sh --no-pull`), or a table was created outside `migrate` (`ALTER TABLE ... OWNER TO impostor_migrator`). |
| API exits with a database TLS error | The certificate does not name `postgres` or the CA does not match: `sudo scripts/postgres-certs.sh --force` and recreate `postgres` and `api`. |
| `172.30.10.0/24` clashes with another network on the VPS | Change the subnet, gateway and the two fixed addresses in `compose.yml` together with the addresses in `traefik.yml` and the constant in `scripts/trusted-proxies.sh`. |
