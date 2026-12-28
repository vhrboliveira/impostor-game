# Reverse proxy

One Traefik for every app of the VPS. It owns port 443, the Cloudflare Origin Certificate and the
firewall rules; each app keeps its own repository, compose project and network, and only drops a
route file here.

```
player ──HTTPS──▶ Cloudflare (proxied DNS, SSL "Full (strict)")
                     │  only Cloudflare IPs reach :443 (ufw), with Cloudflare's client
                     │  certificate (Authenticated Origin Pulls, mTLS)
                     ▼
              Traefik (host network, :443, Cloudflare Origin Certificate)
                 ├── impostor.vhrbo.tech ─▶ 172.30.10.0/24
                 └── next app            ─▶ 172.30.20.0/24
```

## How access is restricted

| Layer | What it does | Where |
| --- | --- | --- |
| ufw | tcp/443 only from Cloudflare's IP ranges; SSH rate-limited; everything else dropped | `scripts/cloudflare.sh` |
| Authenticated Origin Pulls | TLS handshake requires Cloudflare's client certificate: a machine that only spoofs or borrows a Cloudflare IP fails. It is Cloudflare's shared certificate, so it proves "Cloudflare's proxy", not "this zone" | `dynamic/tls.yml` |
| `ipAllowList` | 403 for a connection that does not come from Cloudflare (a second line behind ufw), on every route | `dynamic/cloudflare.yml` |
| `sniStrict` + `Host` rules | names outside the certificate fail the handshake; names without a route get 404 | `dynamic/` |

Traefik runs on the **host network** on purpose: ports published by Docker bypass ufw (Docker
writes its own iptables rules), while a process on the host network is filtered by ufw like any
other.

Routes are files, not Docker labels: labels would need the Docker socket inside Traefik, which is
equivalent to root on the VPS.

**Real client address.** Traefik keeps `X-Forwarded-For` only on connections from Cloudflare and
appends the Cloudflare address, so an app receives `<client>, <cloudflare>`. An app that needs the
client's IP must trust its own gateway (`172.30.N.1`) and the ranges in
`generated/cloudflare-ips.txt`.

## Files

| Path | In git | What |
| --- | --- | --- |
| `compose.yml` | yes | Traefik |
| `scripts/cloudflare.sh` | yes | Cloudflare IPs + origin-pull CA → Traefik config and ufw rules (sudo; also from cron) |
| `secrets/traefik/origin.{pem,key}` | **no** | Cloudflare Origin Certificate |
| `generated/` | **no** | from `cloudflare.sh` (do not edit) |
| `dynamic/{cloudflare,tls}.yml` | **no** | from `cloudflare.sh` (do not edit) |
| `dynamic/<app>.yml` | **no** | route of each app, installed by the app's own deploy |

## 1. Cloudflare (dashboard)

Do this first; the order of the other steps assumes it.

1. **DNS** → for each app, an `A` record (and `AAAA` if the VPS has IPv6), such as
   `impostor.vhrbo.tech`, pointing to the VPS, **Proxied** (orange cloud).
2. **SSL/TLS → Overview** → encryption mode **Full (strict)**.
3. **SSL/TLS → Origin Server → Create Certificate**:
   - "Generate private key and CSR with Cloudflare", key type ECC (or RSA);
   - hostnames `vhrbo.tech` and `*.vhrbo.tech`; validity 15 years; format PEM;
   - copy the **Origin Certificate** and the **Private Key** somewhere safe right away (the
     password manager works): the key is shown only once. They go to the VPS in step 4.
4. **SSL/TLS → Origin Server → Authenticated Origin Pulls** → **On**. (Until Traefik is up the
   site answers 52x anyway; once it is up, Traefik refuses connections without this certificate.)
5. **SSL/TLS → Edge Certificates** → **Always Use HTTPS** on; **Minimum TLS Version** 1.2.
6. **Network** → **WebSockets** on (the default).
7. Leave off anything that injects scripts into pages, which Impostor's Content Security
   Policy blocks: **Rocket Loader**, **Email Address Obfuscation**, automatic **Web Analytics**
   injection. Do not turn on **Under Attack mode** or **Bot Fight Mode**: their JavaScript
   challenges break the API calls.

## 2. VPS base setup (once)

As a sudo user (not root) over SSH with a key:

```bash
sudo apt-get update && sudo apt-get -y upgrade
sudo apt-get install -y unattended-upgrades git curl openssl ufw
```

SSH: keys only. In `/etc/ssh/sshd_config` (or a file in `/etc/ssh/sshd_config.d/`) set
`PasswordAuthentication no` and `PermitRootLogin no`, then `sudo systemctl reload ssh`. Keep the
current session open and check that a new one still logs in before closing it.

**Firewall.** Allow SSH **before** enabling ufw, or the session drops and the VPS is locked out
(change 22 if SSH listens elsewhere; with a fixed home IP, `sudo ufw allow from <your-ip> to any
port 22 proto tcp` is tighter than `limit`):

```bash
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw limit 22/tcp
sudo ufw enable
sudo ufw status verbose
```

Port 443 is opened later by `scripts/cloudflare.sh`, for Cloudflare's ranges only. Port 80 stays
closed: Cloudflare redirects HTTP to HTTPS at the edge and only talks HTTPS to the server.

**Docker Engine** (official repository):

```bash
sudo install -m 0755 -d /etc/apt/keyrings
sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
sudo chmod a+r /etc/apt/keyrings/docker.asc
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}") stable" \
  | sudo tee /etc/apt/sources.list.d/docker.list >/dev/null
sudo apt-get update
sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
sudo usermod -aG docker "$USER"   # log out and back in afterwards
```

Being in the `docker` group is equivalent to root: keep that user's SSH key safe.

## 3. Code

```bash
sudo install -d -o "$USER" -g "$USER" /opt/proxy
git clone <url of this repository> /opt/proxy
```

Clone as the user who deploys the apps: their deploys write to `dynamic/`.

## 4. Cloudflare Origin Certificate

From step 1.3:

```bash
cd /opt/proxy
sudo install -d -m 700 secrets secrets/traefik
sudo nano --noautoindent secrets/traefik/origin.pem   # paste the Origin Certificate
sudo nano --noautoindent secrets/traefik/origin.key   # paste the Private Key
sudo chmod 600 secrets/traefik/origin.key
```

## 5. Cloudflare ranges, Traefik config, firewall

```bash
sudo scripts/cloudflare.sh
sudo ufw status numbered   # 443/tcp ALLOW from each Cloudflare range, tagged cloudflare-https
```

Weekly refresh (Cloudflare rarely changes its ranges; the script only restarts what changed, and
refuses an empty or odd download instead of closing the firewall):

```bash
sudo tee /etc/cron.d/proxy-cloudflare >/dev/null <<'EOF'
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
17 4 * * 1 root /opt/proxy/scripts/cloudflare.sh >>/var/log/proxy-cloudflare.log 2>&1
EOF
```

## 6. Start

```bash
docker compose up -d --wait
sudo ss -tlnp   # besides 127.0.0.x: only sshd (22) and traefik (443)
```

## Add an app

1. **DNS**: a proxied record for its host name. `*.vhrbo.tech` is already in the certificate; a
   deeper name (`a.b.vhrbo.tech`) or another domain is not (see below).
2. **Subnet**: take the next free one, check it against `ip route`, and add it to this table.

   | App | Compose project | Subnet |
   | --- | --- | --- |
   | Impostor | `impostor` | `172.30.10.0/24` |
   | (next) | | `172.30.20.0/24` |

3. **Compose**: a unique `name:`, no `ports:`, and a fixed address for the container that Traefik
   reaches:

   ```yaml
   name: myapp
   services:
     app:
       build: .
       restart: unless-stopped
       networks:
         edge:
           ipv4_address: 172.30.20.10
   networks:
     edge:
       ipam:
         config:
           - subnet: 172.30.20.0/24
             gateway: 172.30.20.1
   ```

4. **Route**: keep `traefik.yml` in the app's repository. Router and service names are shared by
   every app, so prefix them with the app's name:

   ```yaml
   http:
     routers:
       myapp:
         rule: "Host(`myapp.vhrbo.tech`)"
         entryPoints: [websecure]
         service: myapp
     services:
       myapp:
         loadBalancer:
           servers:
             - url: "http://172.30.20.10:3000"
   ```

   ```bash
   docker compose up -d --build
   install -m 644 traefik.yml /opt/proxy/dynamic/myapp.yml   # Traefik reloads it on its own
   ```

To remove an app, delete its file from `dynamic/`.

**Another domain** needs its own Origin Certificate in `secrets/traefik/`, listed under
`tls.certificates` in the app's route file (as in `dynamic/tls.yml`), and steps 1.2, 1.4 and 1.5 in
its Cloudflare zone.

## Operations

Run from `/opt/proxy`. Stopping this project takes every app offline.

| Task | Command |
| --- | --- |
| Update after a push | `git pull --ff-only && sudo scripts/cloudflare.sh && docker compose up -d` |
| Status | `docker compose ps` |
| Logs | `docker compose logs -f traefik` |
| Replace the Origin Certificate | overwrite the files in `secrets/traefik/`, then `docker compose restart traefik` |

## Troubleshooting

| Symptom | Likely cause |
| --- | --- |
| Cloudflare 521 | Traefik is down (`docker compose ps`), or ufw lacks the Cloudflare rules (`sudo scripts/cloudflare.sh`). |
| Cloudflare 525 / 526 | SSL mode is not "Full (strict)", the origin certificate files are wrong or do not cover the host name, or Authenticated Origin Pulls is off (step 1.4). |
| 404 from Traefik | No route for that host name: the app's file is missing from `dynamic/`, or has an error (`docker compose logs traefik`). |
| 502 / 504 | The app is down, or its address differs from the one in its route file. |
| 403 from Traefik | The connection did not come from a Cloudflare address: the record is not proxied, or the ranges are stale (`sudo scripts/cloudflare.sh`). |
| "failed to find any PEM data in certificate input" | `origin.pem` or `origin.key` is not valid PEM (often a `-----BEGIN` line indented by the editor). `sudo scripts/cloudflare.sh` checks both files. |
