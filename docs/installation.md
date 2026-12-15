# Installation guide (fresh Raspberry Pi)

End-to-end walkthrough from blank SD card to a working Borzoi login.

**Estimated time**: 30-45 minutes, most of it waiting.

## Prerequisites

**Hardware**:
- Raspberry Pi 4 or 5 (8GB RAM recommended, 4GB works)
- 32GB+ microSD card (A2 class, or better: SSD via USB 3)
- Power supply (official PSU recommended)
- Ethernet cable or Wi-Fi access
- A monitor + keyboard for first boot, OR SSH pre-configured on the card

**Credentials packet** (from [customer-onboarding.md](customer-onboarding.md)):
- Registry pull token (`GHCR_USER` / `GHCR_TOKEN`, shared across installs)
- Connection key for this installation (`vhs_<id>_…`)
- Bootstrap admin email

**Network**:
- Outbound internet access (image pulls from `ghcr.io`, Cloudflare Tunnel connector)
- **No port forwarding required** — the stack binds to `127.0.0.1:8080`
  and is exposed publicly through a Cloudflare Tunnel (see [cloudflare-tunnel.md](cloudflare-tunnel.md))

**Cloudflare Tunnel** (optional but recommended):
- A Zero Trust account (free tier is fine — https://one.dash.cloudflare.com)
- A tunnel created in Networks → Tunnels → Create, with its connector token
- A public hostname configured on that tunnel: the installation's hostname from the portal (`<geohash>-<random>.voltini.cloud`) → `http://localhost:8080`
- See [cloudflare-tunnel.md](cloudflare-tunnel.md) for the naming convention

## Step 1 — Flash Raspberry Pi OS

1. Download **Raspberry Pi Imager** from https://www.raspberrypi.com/software/
2. Choose the Pi model.
3. Operating system: **Raspberry Pi OS Lite (64-bit)** — no desktop needed.
4. Storage: the SD card.
5. Click the gear icon (⚙) to pre-configure:
   - Hostname: `borzoi`
   - Enable SSH with password or key auth
   - Username + password (e.g. `borzoi` / something strong)
   - Wi-Fi credentials (if not using Ethernet)
   - Locale: set to the customer's timezone
6. Write the card, insert it into the Pi, and power on.

## Step 2 — First SSH connection

Find the Pi's IP (check your router's DHCP table or use `ping borzoi.local`):

```bash
ssh borzoi@<pi-ip>
```

Set a static IP or DHCP reservation in your router so the address doesn't change.

## Step 3 — Update the OS

```bash
sudo apt update
sudo apt full-upgrade -y
sudo reboot
```

Reconnect after the reboot.

## Step 4 — Install Docker + Docker Compose

Use the official Docker install script (includes Compose v2):

```bash
curl -fsSL https://get.docker.com | sudo sh
sudo usermod -aG docker $USER
newgrp docker    # or log out and back in
docker compose version    # should print v2.x.x
```

## Step 5 — Install the supporting tools

```bash
sudo apt install -y openssl git jq curl
```

- `openssl` — secret generation
- `git` — fetching borzoi-deploy
- `jq` — merging docker config (optional but nice)
- `curl` — used by `scripts/set-hub-secret.sh` to verify the connection key against central

No AWS tooling is needed. Images come from `ghcr.io` via a plain `docker login`,
and the nightly backup's AWS credentials are fetched at run time by the AWS CLI
*inside* the backup container.

## Step 6 — Create the install directory

```bash
sudo mkdir -p /opt/borzoi
sudo chown $USER:$USER /opt/borzoi
```

## Step 7 — Clone the deploy bundle

```bash
git clone --depth 1 https://github.com/borzoihub/borzoi-deploy.git /opt/borzoi
cd /opt/borzoi
```

Replace the URL with wherever your `borzoi-deploy` repo lives. If public, no auth needed. If private, use HTTPS with a token or SSH with a deploy key.

## Step 8 — Run `setup.sh`

```bash
cd /opt/borzoi
./setup.sh
```

### Running setup.sh

Before the prompts, `setup.sh` offers to expand the root partition to the
whole SD card, turns Wi-Fi power save off, and points the network profiles at
public DNS resolvers (flaky router DNS breaks image pulls).

You'll be prompted for the following, in order:

| Prompt | What to enter | From credentials packet |
|---|---|---|
| `Registry username (machine account)` | press Enter for the default `voltini-autobot` | yes |
| `Registry token` | the `read:packages` PAT from the credentials packet | yes |
| `Bootstrap admin email` | e.g. `admin@acme.example` | yes |
| `Cloudflare Tunnel token` | paste either the full `sudo cloudflared service install <token>` line or just the `eyJ...` token — setup.sh extracts it either way. Leave empty to configure later. | yes or skip |
| `Cloudflare API token` | only asked when a tunnel token was given: a token with *Cloudflare Tunnel:Edit* + *DNS:Edit*, to create the routes and DNS records for you. Leave empty to configure them in the Zero Trust dashboard. | no |
| `Public hostname for this Hub` | only asked when an API token was given, e.g. `pilot1.voltini.cloud` | no |

The registry token is the same for every site; the **connection key is not** and
is installed separately in step 8b below.

> **There are no AWS credentials in `.env`.** The five `BORZOI_AWS_*` /
> `S3_BUCKET` / `SES_SENDER` variables that older installs carried are gone —
> the S3/SES code behind them was dead and has been removed. Stale lines in an
> existing `.env` are ignored, so no host needs hand-editing to boot.

What happens after the prompts:

1. **Registry login verified** — `docker login ghcr.io` with the supplied token, right after the token prompt. If it fails, `setup.sh` exits; run it again.
2. **Secret generation** — DB password (32 chars), JWT secret (48 chars), bootstrap admin password (24 chars) are auto-generated.
3. **.env written** to `/opt/borzoi/.env`, mode 600.
4. **Directories created** — `data/postgres`, `data/backups`, `data/upgrade`, `nginx/templates`, and `data/matter` + `data/matter-ipc` owned by uid 1000 (the containers' `node` user). `data/matter` holds the Hub's Matter fabric keys — see [matter.md](matter.md).
   Then `scripts/matter-network.sh` persistently sets `accept_ra=2` and `accept_ra_rt_info_max_plen=64` on the LAN interface (`/etc/sysctl.d/90-matter.conf`) so the Pi learns the route to a Thread network.
5. **Images pulled** — `docker compose pull`.
6. **Stack brought up** — `docker compose up -d`. Binds to `127.0.0.1:8080`.
7. **Nightly backup cron installed** — `scripts/db-backup.sh` at 02:00, dumps to `data/backups/`.
8. **Cloudflare Tunnel enrolled** (if a token was provided) — installs `cloudflared` via apt, runs `cloudflared service install <token>`, starts as a systemd service. With an API token it also creates the routes `<hostname>` → `http://localhost:8080` and `ssh-<hostname>` → `ssh://127.0.0.1:22`, plus their DNS records.

At the end, the admin credentials are printed **once**:

```
============================================================
Voltini admin login (save this — shown only once):
  URL:      http://localhost:8080
  Email:    admin@acme.example
  Password: aB3-Kf9s-VxLm-...
============================================================
```

Copy this to a password manager immediately. It is not stored anywhere retrievable.

## Step 8b — Install the connection key

The one credential this Hub holds for Voltini. It is what lets the Hub back up
to Voltini's S3 bucket, so that no long-lived cloud credential has to live on
this SD card.

```bash
cd /opt/borzoi
./scripts/set-hub-secret.sh          # prompts, hidden input
```

Paste the `vhs_<id>_…` value from the credentials packet. The script validates
it, writes `.env`, and confirms it against central — if the paste is wrong it
restores the previous `.env` and nothing changes.

Then confirm in the installer portal that the installation shows a time under
**Senast använd**. That is how you know the Hub actually picked the key up.

Full lifecycle — replacing the key safely on a live site, blocking a leaked one,
and enabling nightly cloud backups: [connection-key.md](connection-key.md).

## Step 9 — First login

Through the Cloudflare Tunnel (if configured during setup.sh), visit the public hostname you set up in the Zero Trust dashboard. Cloudflare terminates HTTPS and forwards to `http://localhost:8080` on the Pi.

Without Cloudflare Tunnel, SSH-port-forward to test:

```bash
# From your laptop:
ssh -L 8080:localhost:8080 borzoi@<pi-ip>
# Then browse to http://localhost:8080 on your laptop
```

1. Log in with the bootstrap admin email + password.
2. You should reach the main dashboard.
3. The backend logs (`docker compose logs backend -f`) will show "waiting for required settings" messages every 60s — this is expected until you fill in the installation settings.

## Step 10 — Configure the installation

Via the Borzoi UI, enter:
- Installation settings (latitude, longitude, solar sections)
- Battery settings (capacity, charge limits)
- Heating settings (max/min flow temp, curve parameters)
- Spot price settings (tariff, pricing area)
- EV charging settings (if applicable)
- Device configuration (map smart-meter, inverter, EV charger, heat pump to the discovered Homey / Home Assistant devices, or to Modbus TCP devices added under Settings → Devices)

Within 60 seconds of saving the last required setting, the scheduler, flow-temp regulator, and ingestion services activate automatically. No restart required. The "waiting for required settings" log messages stop.

## Step 11 — Verify

```bash
cd /opt/borzoi
docker compose ps           # all services should be "Up" or "Exited" (frontend is a one-shot)
docker compose logs -f backend    # look for scheduler ticks, no more "waiting"
```

Check that actual device metrics are coming in (settings → insights → devices in the UI).

## Done

The stack restarts automatically on Pi reboot (`restart: unless-stopped`). The frontend one-shot re-runs on every `docker compose up` to refresh the static volume.

Next: [updating.md](updating.md), [troubleshooting.md](troubleshooting.md).
